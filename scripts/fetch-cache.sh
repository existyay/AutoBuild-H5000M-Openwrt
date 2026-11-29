#!/usr/bin/env bash
#
# fetch-cache.sh — pull the build cache archive from ghcr.io in byte ranges.
#
# Why this exists: `oras pull` fetches the whole 15–16 GB layer as ONE stream,
# and that stream has failed in three separate ways on this project:
#
#   copy failed: stream error: stream ID 1; PROTOCOL_ERROR      (HTTP/2)
#   copy failed: unexpected EOF                                  (HTTP/1.1)
#   Error: failed to copy content to .buildcache/build-cache.tar.zst
#
# Measured on run 45993186434 (2026-11-27): the GET stopped after
# 5,609,881,600 of 16,645,497,959 bytes with no error other than "unexpected
# EOF", the cache was abandoned, and the job spent 184 minutes compiling what
# it already had.  The same blob is perfectly readable in pieces: a Range
# request for bytes 0-1023, for 5,000,000,000-5,000,000,1023 and for the last
# 800 bytes all answer 206.  So the transfer is what breaks, not the object.
#
# This script therefore never opens the long stream.  It reads the manifest,
# then asks for one chunk at a time, retrying only the chunk that failed.  A
# 64 MiB chunk that dies costs 64 MiB, not 16 GB.
#
# It also resumes: a chunk that arrived intact is left in place and skipped on
# a later attempt, so a run that gets to 90% and dies does not start over.
#
# Usage:
#   scripts/fetch-cache.sh <image> <tag> <output-dir>
#
#   image       registry path WITHOUT a tag, e.g. ghcr.io/owner/repo/buildcache
#   tag         the tag to fetch
#   output-dir  directory to write build-cache.tar.zst and build-cache.sha256
#
# Environment:
#   GH_TOKEN    a token that can read the package (GITHUB_TOKEN is fine)
#   GH_ACTOR    the login the token belongs to
#   CACHE_CHUNK_BYTES   chunk size, default 67108864 (64 MiB)
#   CACHE_CHUNK_RETRIES per-chunk attempts, default 5
#   CACHE_PARALLEL      chunks fetched concurrently, default 4
#
# Why more than one stream: the bytes are not slow, the per-request latency is.
# Measured against the 16.6 GB archive, 4 x 32 MiB took 29 s sequentially and
# 7 s concurrently — a 4x win at the default 4 how-many-at-once.  Each worker
# resolves its OWN signed URL, because the `se=` expiry is per URL and one URL
# replayed across hundreds of chunks is what broke the first version.
#
# Exit status: 0 only when the archive is present AND its sha256 matches the
# sidecar that was pushed with it.  Every failure path prints why, because the
# whole point is that "the cache was unusable" must never again be reported as
# "there was no cache".

set -euo pipefail

image="${1:?usage: fetch-cache.sh <image> <tag> <output-dir>}"
tag="${2:?usage: fetch-cache.sh <image> <tag> <output-dir>}"
out="${3:?usage: fetch-cache.sh <image> <tag> <output-dir>}"

chunk="${CACHE_CHUNK_BYTES:-67108864}"
retries="${CACHE_CHUNK_RETRIES:-5}"
parallel="${CACHE_PARALLEL:-4}"
archive="${out}/build-cache.tar.zst"
sidecar="${out}/build-cache.sha256"

die() {
	printf '[cache] %s\n' "$*" >&2
	exit 1
}
log() { printf '[cache] %s\n' "$*"; }

# Validated AFTER die() exists: a function that is not yet defined is not a
# failure bash can report usefully (it exits 127 with "command not found").
case "$parallel" in
'' | *[!0-9]*) die "CACHE_PARALLEL must be a positive integer, got '${parallel}'" ;;
esac
[ "$parallel" -ge 1 ] || die "CACHE_PARALLEL must be at least 1, got ${parallel}"

command -v curl >/dev/null 2>&1 || die "curl is not installed"
command -v python3 >/dev/null 2>&1 || die "python3 is not installed (used to read the manifest JSON)"

# An action/token pair.  GITHUB_TOKEN is accepted by ghcr.io as the password for
# the actor that minted it; for an anonymous read both are simply empty.
actor="${GH_ACTOR:-}"
token="${GH_TOKEN:-}"

auth=()
[ -n "$token" ] && auth=(-u "${actor}:${token}")

# ---- 1. a registry token -------------------------------------------------
#
# ghcr.io hands out a bearer token for a repository scope; the blob endpoint
# needs that, not the GitHub token itself.
registry="${image%%/*}"
repository="${image#*/}"
case "$image" in
*/*/*) : ;;
*) die "image '${image}' does not look like a registry path (expected host/owner/repo[/suffix])" ;;
esac

bearer="$(
	curl -fsS "${auth[@]}" \
		"https://${registry}/token?service=${registry}&scope=repository:${repository}:pull" 2>/dev/null |
		python3 -c 'import json,sys; print(json.load(sys.stdin).get("token",""))' 2>/dev/null
)" || bearer=""
if [ -z "$bearer" ]; then
	# Retry without credentials: a public package still issues a token to an
	# anonymous request, and that is the normal case for this repository.
	bearer="$(
		curl -fsS "https://${registry}/token?service=${registry}&scope=repository:${repository}:pull" 2>/dev/null |
			python3 -c 'import json,sys; print(json.load(sys.stdin).get("token",""))' 2>/dev/null
	)" || bearer=""
fi
[ -n "$bearer" ] || die "could not obtain a pull token for ${image} (HTTP error or no token in the response)"
hdr=(-H "Authorization: Bearer ${bearer}")

# ---- 2. the manifest -----------------------------------------------------
manifest="$(
	curl -fsS "${hdr[@]}" \
		-H 'Accept: application/vnd.oci.image.manifest.v1+json' \
		-H 'Accept: application/vnd.docker.distribution.manifest.v2+json' \
		"https://${registry}/v2/${repository}/manifests/${tag}" 2>/dev/null
)" || die "manifest ${image}:${tag} not found (a first run legitimately has none)"

# The archive is the big tar layer; the sidecar is the tiny one.  Picking by
# media type and size rather than by position keeps this working if the push
# order ever changes.
read -r blob_digest blob_size sums_digest sums_size < <(
	printf '%s' "$manifest" | python3 -c '
import json, sys
m = json.load(sys.stdin)
tars = [l for l in m.get("layers", []) if l.get("mediaType", "").endswith(".tar")]
if not tars:
    sys.exit("no tar layer in the manifest")
tars.sort(key=lambda l: l.get("size", 0))
if len(tars) < 2:
    sys.exit("the manifest has only one layer, so there is no checksum sidecar "
             "(pushes from before the sidecar existed look like this); such a "
             "cache cannot be verified and is refused")
small, big = tars[0], tars[-1]
sys.stdout.write("%s %d %s %d\n" % (big["digest"], big["size"], small["digest"], small["size"]))
'
) || die "could not read the layer list out of the manifest for ${image}:${tag}"

# Strip a CR that a Windows-side python may append; it would land inside
# arithmetic expressions below and be reported as a syntax error.
blob_digest="${blob_digest%$'\r'}"
blob_size="${blob_size%$'\r'}"
sums_digest="${sums_digest%$'\r'}"
sums_size="${sums_size%$'\r'}"

log "archive ${blob_size} bytes, sidecar ${sums_size} bytes"
[ "$blob_size" -gt 0 ] || die "the manifest reports a zero-length archive"

mkdir -p "$out"

# ---- 3. the blob URL -----------------------------------------------------
#
# The registry answers the blob path with a 307 to signed storage.  The signed
# URL must NOT receive the Authorization header — it carries its own signature
# and rejects a stray bearer token.  So each blob's redirect is resolved once
# and the ranges go straight at the result.
#
# NB: no `-f` here.  curl reports a write error (exit 23) on this redirect while
# still printing the Location, so `-f` would turn a usable probe into a
# failure.  The only thing wanted from this request is %{redirect_url}.
resolve_blob_url() { # <digest> — echoes the URL to fetch the bytes from
	local digest="$1" url
	# No `|| url=""`: curl exits 23 (write error) on this redirect while still
	# printing the Location, and discarding the output on a non-zero status is
	# exactly how the first version lost every signed URL.
	url="$(
		curl -sS -o /dev/null -w '%{redirect_url}' "${hdr[@]}" \
			"https://${registry}/v2/${repository}/blobs/${digest}" 2>/dev/null
	)"
	# Some registries serve the bytes directly instead of redirecting.
	[ -n "$url" ] || url="https://${registry}/v2/${repository}/blobs/${digest}"
	printf '%s' "$url"
}

fetch_range() { # <digest> <offset> <length> <dest>
	# The signed storage URL carries `se=` (expiry, ~9 minutes) and `sig=` over
	# the digest; replaying it for hundreds of chunks is exactly how the first
	# version died at chunk 94 with HTTP 000.  So the URL is re-resolved on
	# every attempt instead of being hoisted out of the loop.
	local digest="$1"
	local off="$2"
	local len="$3"
	local dest="$4"
	local end=$((off + len - 1))
	local attempt=1 code url direct auth_args=()
	while [ "$attempt" -le "$retries" ]; do
		url="$(resolve_blob_url "$digest")"
		direct=0
		case "$url" in
		"https://${registry}/v2/"*) direct=1 ;;
		esac
		auth_args=()
		[ "$direct" = "1" ] && auth_args=("${hdr[@]}")
		code="$(
			curl -sS -o "$dest.tmp" -w '%{http_code}' "${auth_args[@]}" \
				--max-time 600 --retry 2 --retry-delay 5 \
				-H "Range: bytes=${off}-${end}" "$url" 2>/dev/null
		)" || code="000"
		# 200 means the server ignored Range and started a full-body reply:
		# writing that into a chunk file would corrupt the result, so it is
		# treated as a failure and the offset is retried.
		if [ "$code" = "206" ] && [ -f "$dest.tmp" ] && [ "$(stat -c '%s' "$dest.tmp")" = "$len" ]; then
			mv -f "$dest.tmp" "$dest"
			return 0
		fi
		rm -f "$dest.tmp"
		log "chunk at ${off} failed (HTTP ${code}, attempt ${attempt}/${retries})"
		attempt=$((attempt + 1))
		[ "$attempt" -le "$retries" ] && sleep $((attempt * 3))
	done
	return 1
}

# ---- 4. the sidecar ------------------------------------------------------
#
# Two GETs are needed regardless: the registry endpoint itself, and then the
# signed storage URL it redirects to.  `curl -L` would follow it, but then the
# bearer token would be replayed at the signed URL, which rejects it.
if ! fetch_range "$sums_digest" 0 "$sums_size" "$sidecar"; then
	die "could not download the checksum sidecar (${sums_size} bytes) — the cache cannot be verified, so it is not used"
fi
chmod 0644 "$sidecar"

# ---- 5. the archive, one range at a time ---------------------------------
#
# Chunks land in .part.N files and are concatenated at the end.  A re-run finds
# the chunks that already arrived at their full size and skips them, which is
# what makes this resumable without range arithmetic against a growing file.
#
# The chunk size is recorded next to them: resuming with a DIFFERENT size would
# silently glue mismatched offsets together, so a size change starts over
# instead.
parts="${out}/.chunks"
if [ -f "${parts}/.chunk-size" ]; then
	previous="$(cat "${parts}/.chunk-size" 2>/dev/null || echo '')"
	if [ "$previous" != "$chunk" ]; then
		log "chunk size changed (${previous} -> ${chunk}); discarding ${parts} rather than mixing offsets"
		rm -rf "$parts"
	fi
fi
mkdir -p "$parts"
printf '%s\n' "$chunk" >"${parts}/.chunk-size"

total_chunks=$(((blob_size + chunk - 1) / chunk))
log "fetching ${blob_size} bytes in ${total_chunks} chunk(s) of ${chunk} bytes"

chunk_len() { # <index> — echoes the byte length of that chunk
	local i="$1" off
	off=$((i * chunk))
	if [ $((off + chunk)) -gt "$blob_size" ]; then
		echo $((blob_size - off))
	else
		echo "$chunk"
	fi
}

# Collect the chunks that still have to arrive, then split them across the
# workers round-robin.  That keeps every worker busy to the end without needing
# a lock: worker N handles indices N, N+parallel, N+2*parallel, … and a slow
# chunk only delays its own worker, not the whole run.
resumed=0
pending=()
rm -f "${parts}/.failed"
for ((i = 0; i < total_chunks; i++)); do
	dest="${parts}/$(printf '%06d' "$i").part"
	len="$(chunk_len "$i")"
	if [ -f "$dest" ] && [ "$(stat -c '%s' "$dest")" = "$len" ]; then
		resumed=$((resumed + 1))
		continue
	fi
	pending+=("$i")
done
[ "$resumed" -gt 0 ] && log "resumed ${resumed} chunk(s) that an earlier attempt had already fetched"
log "${#pending[@]} chunk(s) to fetch, ${parallel} at a time"
fetch_worker() { # <lane> — fetches every parallel-th pending chunk starting at lane
	local lane="$1" n=0 i off len dest
	for ((n = lane; n < ${#pending[@]}; n += parallel)); do
		i="${pending[n]}"
		off=$((i * chunk))
		len="$(chunk_len "$i")"
		dest="${parts}/$(printf '%06d' "$i").part"
		if ! fetch_range "$blob_digest" "$off" "$len" "$dest"; then
			printf 'failed:%d\n' "$i" >>"${parts}/.failed"
		fi
	done
}

if [ "${#pending[@]}" -gt 0 ]; then
	lanes="$parallel"
	[ "$lanes" -gt "${#pending[@]}" ] && lanes="${#pending[@]}"
	for ((lane = 0; lane < lanes; lane++)); do
		fetch_worker "$lane" &
	done
	wait
	if [ -f "${parts}/.failed" ]; then
		failed="$(wc -l <"${parts}/.failed" | tr -d ' ')"
		die "${failed} of ${#pending[@]} chunk(s) could not be downloaded after ${retries} attempts each — the archive is incomplete, so it is not used (re-run: intact chunks are kept)"
	fi
fi

# Every chunk must now be exactly its expected size; a short one would silently
# shift every later offset once they are concatenated.
for ((i = 0; i < total_chunks; i++)); do
	dest="${parts}/$(printf '%06d' "$i").part"
	len="$(chunk_len "$i")"
	[ -f "$dest" ] || die "chunk ${i}/${total_chunks} is missing after the fetch — the archive is incomplete, so it is not used"
	actual="$(stat -c '%s' "$dest")"
	[ "$actual" = "$len" ] || die "chunk ${i}/${total_chunks} is ${actual} bytes but should be ${len} — refusing to concatenate"
done
log "${total_chunks}/${total_chunks} chunks present"

cat "${parts}"/*.part >"$archive"
rm -rf "$parts"

size="$(stat -c '%s' "$archive")"
[ "$size" = "$blob_size" ] || die "assembled archive is ${size} bytes but the manifest says ${blob_size} — refusing to use it"
log "assembled ${size} bytes"

# ---- 6. verify -----------------------------------------------------------
#
# The sidecar was pushed with the archive, so a mismatch here means the bytes
# that arrived are not the bytes that were stored.  Both are removed: a partial
# archive left in place is what makes the next run fail late.
if ! (cd "$out" && sha256sum -c build-cache.sha256 >/dev/null 2>&1); then
	want="$(cut -d' ' -f1 "$sidecar" 2>/dev/null || echo '?')"
	got="$(sha256sum "$archive" | cut -d' ' -f1)"
	rm -f "$archive" "$sidecar"
	die "sha256 mismatch (want ${want}, got ${got}) — the archive was discarded"
fi

log "archive verified: $(cut -d' ' -f1 "$sidecar")"
