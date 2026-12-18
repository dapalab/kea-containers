#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# The fuse job of build.yml: turn the per-architecture images that the build
# jobs pushed by digest into multi-arch images, check them, sign them, and
# only then move the version tags. One subcommand per workflow step, run in
# this order:
#
#   fuse.sh create       combine each image's two architectures under its
#                        stamped tag (3.2.1-20261218-2004) only
#   fuse.sh verify-arch  check each new image really is amd64 + arm64
#   fuse.sh verify-sbom  check each new image's SBOM names Kea, right version
#   fuse.sh sign         sign each new image and its two platform images
#   fuse.sh move-tags    point the moving tags (3.2, 3.2.1, 3.0-lts, ...) at
#                        the signed images
#
# It lived inline in build.yml until D33. As a script, shellcheck checks it,
# and it can be run against a local registry (see D29 and D33 for how).
#
# Environment:
#   REGISTRY, OWNER      where the images are, e.g. ghcr.io and dapalab
#   CREATED              the run's timestamp, for `create` (see build.yml)
#   GITHUB_REPOSITORY    owner/repo, for the signature identity in `sign`
#   FUSE_DIGESTS         per-arch digests from the build jobs
#                        (default /tmp/digests)
#   FUSE_PLAN            state passed between subcommands
#                        (default /tmp/fuse-plan)
#   FUSE_RETRY_DELAY     first wait before a retry, seconds (default 15)
#   FUSE_SIGN_DELAY      wait between signing attempts (default 45)
#                        The two delays are only for testing it locally.
#
# Every registry and Sigstore call goes through retry.sh (D33). The checks
# themselves aren't retried, only the calls that fetch what they check.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RETRY="$ROOT/build/retry.sh"
MATRIX="$ROOT/scripts/matrix.py"
DIGESTS="${FUSE_DIGESTS:-/tmp/digests}"
PLAN="${FUSE_PLAN:-/tmp/fuse-plan}"
: "${REGISTRY:?}" "${OWNER:?}"

branches() {
  python3 -c "import json,sys;print(' '.join(json.load(open(sys.argv[1]))['branches']))" \
    "$ROOT/versions.json"
}

retry() { "$RETRY" -d "${FUSE_RETRY_DELAY:-15}" "$@"; }

# The digests of everything a manifest list points at, sorted, one per line.
# For a single image manifest, its own digest.
children() {  # children <ref> <raw manifest json>
  if jq -e 'has("manifests")' >/dev/null <<<"$2"; then
    jq -r '.manifests[].digest' <<<"$2" | sort -u
  else
    printf '%s\n' "${1##*@}"
  fi
}

# Fetch a raw manifest, telling "no such tag" apart from "couldn't ask".
# Prints the manifest and returns 0 if it exists, returns 1 if the registry
# says it doesn't, and retries anything else like retry.sh would before
# returning 2. (Returns rather than exits: it runs in a $(...) subshell,
# where an exit would only leave the subshell.) Not retry.sh itself, because "not found" is a normal
# answer here, and retrying it would add 45 seconds per image to every run.
raw_or_absent() {  # raw_or_absent <ref>
  local ref="$1" err n=1 delay="${FUSE_RETRY_DELAY:-15}" out
  err="$(mktemp)"
  while :; do
    if out="$(docker buildx imagetools inspect --raw "$ref" 2>"$err")"; then
      rm -f "$err"; printf '%s' "$out"; return 0
    fi
    if grep -qE ': not found$' "$err"; then
      rm -f "$err"; return 1
    fi
    if [ "$n" -ge 3 ]; then
      cat "$err" >&2; rm -f "$err"
      echo "::error::could not read ${ref} after 3 attempts" >&2
      return 2
    fi
    echo "::warning::reading ${ref} failed (attempt ${n}/3), retrying in ${delay}s: $(tail -1 "$err")" >&2
    sleep "$delay"; delay=$((delay * 2)); n=$((n + 1))
  done
}

###############################################################################
cmd_create() {
  # The stamped tag comes from the same timestamp as the images' created
  # label, so 3.2.0-20260920-2244 always names a build labelled
  # 2026-09-20T22:44Z. Taking a fresh `date` here could let the two disagree
  # on a run that crosses midnight UTC.
  #
  # To the minute, not just the day: images rebuild whenever a Renovate
  # update merges as well as weekly, and four builds ran on 2026-09-20
  # alone. See docs/DECISIONS.md D10.
  : "${CREATED:?}"
  local STAMP
  STAMP="$(printf '%s' "$CREATED" \
            | sed -E 's/^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}).*$/\1\2\3-\4\5/')"
  case "$STAMP" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9]) ;;
    *) echo "::error::bad stamp derived from CREATED=$CREATED"; exit 1 ;;
  esac
  echo "immutable tag stamp: $STAMP"

  # Two passes, so the set of images is updated together, like each image
  # is. Pass 1 checks every (branch, image) and writes a plan, without
  # tagging anything. Pass 2 applies the plan. Before this, a missing digest
  # or a clashing stamped tag on image 5 showed up after images 1-4 were
  # already retagged, leaving kea-dhcp4:3.0 on a different build from
  # kea-dhcp6:3.0, with no visible error.
  #
  # This narrows the window rather than closing it: a registry error during
  # pass 2 can still stop part-way, because the registry can't update several
  # tags as one transaction. See D27.
  rm -rf "$PLAN"; mkdir -p "$PLAN"
  : > "$PLAN/sign-refs.txt"
  local branch img arch f immutable t existing raw want have rc
  for branch in $(branches); do
    for img in $("$MATRIX" images "$branch"); do
      local refs=()
      for arch in amd64 arm64; do
        f="${DIGESTS}/digests-${branch}-${arch}/${img}"
        if [ ! -f "$f" ]; then
          echo "::error::missing digest for kea-${img} ${branch}/${arch} - nothing tagged"
          exit 1
        fi
        refs+=("${REGISTRY}/${OWNER}/kea-${img}@$(cat "$f")")
      done

      local tags=()
      mapfile -t tags < <("$MATRIX" tags "$branch" "$img" \
                            --stamp "$STAMP" \
                            --registry "$REGISTRY" --owner "$OWNER")

      immutable=""
      for t in "${tags[@]}"; do
        case "$t" in *-"$STAMP") immutable="$t" ;; esac
      done
      if [ -z "$immutable" ]; then
        echo "::error::no immutable tag in the list for kea-${img} - nothing tagged"
        exit 1
      fi

      # The stamped tag mustn't already exist. Runs on main are queued one at
      # a time and a build takes 17+ minutes, so two runs shouldn't be able to
      # tag in the same minute. But overwriting a tag we promise never to
      # reuse would be worse than failing the publish, so we check rather
      # than assume.
      #
      # With one exception: an earlier attempt of this same run. "Re-run
      # failed jobs" keeps the matrix job's timestamp, so a rerun after this
      # job got part-way finds its own stamped tags already there. That
      # failed both reruns in November 2026 (D33). If the existing tag holds
      # exactly the images this run built, it is this run's own work, and
      # carrying on reuses it rather than overwriting anything. Anything else
      # under the tag is a genuine clash, and still stops the publish.
      rc=0; existing="$(raw_or_absent "$immutable")" || rc=$?
      case "$rc" in
        0|1) ;;
        *) echo "::error::can't tell whether ${immutable} exists - nothing tagged"; exit 1 ;;
      esac
      if [ "$rc" = 0 ]; then
        have="$(children "$immutable" "$existing")"
        want="$(for r in "${refs[@]}"; do
                  raw="$(retry docker buildx imagetools inspect --raw "$r")"
                  children "$r" "$raw"
                done | sort -u)"
        if [ "$have" = "$want" ]; then
          echo "  ${immutable} already holds this run's images (an earlier attempt); reusing it"
          touch "$PLAN/${branch}-${img}.reuse"
        else
          echo "::error::immutable tag already exists: ${immutable} - nothing tagged"
          echo "It holds different images from this run's, and it is documented"
          echo "as never reused, so this run will not overwrite it."
          exit 1
        fi
      fi

      # The stamped tag is applied now; the rest wait for signing.
      echo "$immutable" > "$PLAN/${branch}-${img}.stamped"
      if ! printf '%s\n' "${tags[@]}" | grep -vxF "$immutable" \
             > "$PLAN/${branch}-${img}.moving"; then
        echo "::error::no moving tags in the list for kea-${img} - nothing tagged"
        exit 1
      fi
      printf '%s\n' "${refs[@]}" > "$PLAN/${branch}-${img}.refs"
      echo "${img}" >> "$PLAN/${branch}.images"
    done
  done
  echo "pre-flight passed for $(cat "$PLAN"/*.images | wc -l) images"

  local stamped idx
  for branch in $(branches); do
    while read -r img; do
      stamped="$(cat "$PLAN/${branch}-${img}.stamped")"
      local refs=()
      mapfile -t refs < "$PLAN/${branch}-${img}.refs"

      echo "::group::kea-${img} (${branch})"
      printf '  tag: %s\n' "$stamped"
      printf '  arch: %s\n' "${refs[@]}"

      if [ -e "$PLAN/${branch}-${img}.reuse" ]; then
        echo "  already created by an earlier attempt of this run"
      else
        retry docker buildx imagetools create --tag "$stamped" "${refs[@]}"
      fi

      # Record the index digest. One signature on the index covers every tag
      # pointing at it (3.2.0-20260920-2244, 3.2.0 and 3.2 share one), and it
      # stays valid when a moving tag later points somewhere else, because it
      # belongs to the bytes. That's why the stamped tag matters: after next
      # week's rebuild, the signature is still reachable through it, while
      # 3.2.0 has moved on.
      #
      # The later steps check, sign and finally retag this digest, so nothing
      # after this point can pick up a different build.
      idx="$(retry docker buildx imagetools inspect "$stamped" \
               --format '{{.Manifest.Digest}}')"
      case "$idx" in
        sha256:*) ;;
        *) echo "::error::no index digest for ${stamped}"; exit 1 ;;
      esac
      echo "$idx" > "$PLAN/${branch}-${img}.index"
      echo "${REGISTRY}/${OWNER}/kea-${img}@${idx}" >> "$PLAN/sign-refs.txt"
      echo "  index: ${idx}"
      echo "::endgroup::"
    done < "$PLAN/${branch}.images"
  done
}

# The new build of each image, by digest. The moving tags (:${branch} and the
# rest) still point at the previous build until move-tags.
new_ref() { echo "${REGISTRY}/${OWNER}/kea-${2}@$(cat "$PLAN/${1}-${2}.index")"; }

###############################################################################
cmd_verify_arch() {
  local fail=0 branch img ref got
  for branch in $(branches); do
    for img in $("$MATRIX" images "$branch"); do
      ref="$(new_ref "$branch" "$img")"
      got="$(retry docker buildx imagetools inspect --raw "$ref" \
             | jq -r '[.manifests[].platform | select(.os=="linux") |
                      "\(.architecture)"] | sort | unique | join(",")')"
      if [ "$got" = "amd64,arm64" ]; then
        echo "  ok    $ref -> $got"
      else
        echo "::error::$ref resolved to [$got], expected amd64,arm64"
        fail=1
      fi
    done
  done
  return "$fail"
}

###############################################################################
# The SPDX document in each image is checked before publishing (smoke gate
# 2), but that only shows the input is there, not that buildx merged it into
# the SBOM it published. This checks what people actually get: the SBOM on
# the image they'll pull lists Kea, at the right version.
#
# Before this, the published SBOM for kea-dhcp4:3.2 listed 25 apk packages
# and didn't mention Kea at all (D23).
cmd_verify_sbom() {
  local fail=0 branch img ref got kea
  for branch in $(branches); do
    kea="$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['branches'][sys.argv[2]]['kea'])" \
             "$ROOT/versions.json" "$branch")"
    for img in $("$MATRIX" images "$branch"); do
      ref="$(new_ref "$branch" "$img")"
      got="$(retry docker buildx imagetools inspect "$ref" --format '{{ json .SBOM }}' \
             | jq -r '[.. | objects | select(.name? == "kea") | .versionInfo]
                      | unique | join(",")')"
      if [ "$got" = "$kea" ]; then
        echo "  ok    $ref -> SBOM names kea $got"
      else
        echo "::error::$ref SBOM has kea version [$got], expected [$kea]"
        fail=1
      fi
    done
  done
  return "$fail"
}

###############################################################################
# Signing comes after the images are confirmed multi-arch. A signature says
# "this repository's CI produced these bytes", so it shouldn't go on an image
# we haven't yet confirmed was put together correctly.
cmd_sign() {
  : "${GITHUB_REPOSITORY:?}"
  local reffile="$PLAN/sign-refs.txt" subjects="$PLAN/sign-subjects.txt"
  test -s "$reffile" || { echo "::error::no refs to sign"; exit 1; }

  # Sign the index and the two platform images inside it, so a digest pinned
  # to one architecture verifies too. Not the attestations, which nobody
  # pulls, so not --recursive, which would sign them as well. On GHCR each
  # signature is two package versions (there's no Referrers API, so cosign
  # adds a tagged index beside the bundle): --recursive meant 10 per index,
  # this is 6. See D25.
  : > "$subjects"
  local ref repo
  while read -r ref; do
    [ -n "$ref" ] || continue
    repo="${ref%@*}"
    local platforms=()
    mapfile -t platforms < <(retry docker buildx imagetools inspect --raw "$ref" \
      | jq -r '.manifests[] | select(.platform.os != "unknown") | .digest')
    # Already checked for amd64+arm64 by verify-arch. Check again here,
    # because a wrong count would quietly sign too little or too much.
    if [ "${#platforms[@]}" -ne 2 ]; then
      echo "::error::${ref} has ${#platforms[@]} platform images, expected 2"
      exit 1
    fi
    printf '%s\n' "$ref" "${platforms[@]/#/${repo}@}" >> "$subjects"
  done < "$reffile"

  # Four attempts, 45 seconds apart, because Sigstore's public services have
  # bad minutes: on 2026-12-14 Rekor answered 502 ("try again in 30
  # seconds") and cosign gave up after its own two quick attempts (D29).
  # Signing again after a failure is harmless; at worst there are two
  # signatures on one digest, and either one verifies.
  local subject
  while read -r subject; do
    echo "::group::sign $subject"
    retry -n 4 -d "${FUSE_SIGN_DELAY:-45}" -x 1 cosign sign "$subject"
    echo "::endgroup::"
  done < "$subjects"

  # Not `cosign verify ... && echo ok`: a failure on the left of && is exempt
  # from set -e, so every image but the last could fail to verify and the
  # step would still pass. That's how it was until D25.
  #
  # Verifying is retried too: it reads from the registry and Rekor, and a
  # retry can't make a bad signature verify, only wait out a bad minute.
  echo "::group::verify what we just signed"
  local fail=0
  while read -r subject; do
    if retry cosign verify "$subject" \
         --certificate-identity-regexp \
           "^https://github\.com/${GITHUB_REPOSITORY}/\.github/workflows/build\.yml@" \
         --certificate-oidc-issuer https://token.actions.githubusercontent.com \
         > /dev/null; then
      echo "  ok    $subject"
    else
      echo "::error::signature does not verify: $subject"
      fail=1
    fi
  done < "$subjects"
  echo "::endgroup::"
  return "$fail"
}

###############################################################################
# Last, and only once everything above has passed: point the moving tags
# (3.2, 3.2.1, 3.0-lts, ...) at the new, signed images. Until now they were
# still on the previous build, which was signed too. So if a check, the
# signing service or the registry fails above, people keep pulling a signed
# image rather than an unsigned one. On 2026-12-14 that is what went wrong:
# the tags moved first, signing then failed, and 9 of 10 moving tags pointed
# at unsigned images. See D29.
#
# A single index given to `imagetools create` is copied byte for byte, so its
# digest, and with it the signature, carries over. We check that rather than
# rely on it: every tag must resolve to the digest we signed.
cmd_move_tags() {
  local fail=0 branch img idx t got
  for branch in $(branches); do
    while read -r img; do
      idx="$(cat "$PLAN/${branch}-${img}.index")"
      local tags=() targs=()
      mapfile -t tags < "$PLAN/${branch}-${img}.moving"
      for t in "${tags[@]}"; do targs+=(--tag "$t"); done

      echo "::group::kea-${img} (${branch}) -> ${idx}"
      retry docker buildx imagetools create "${targs[@]}" \
        "${REGISTRY}/${OWNER}/kea-${img}@${idx}"
      for t in "${tags[@]}"; do
        got="$(retry docker buildx imagetools inspect "$t" --format '{{.Manifest.Digest}}')"
        if [ "$got" = "$idx" ]; then
          echo "  ok    $t"
        else
          echo "::error::$t resolves to $got, not the signed ${idx}"
          fail=1
        fi
      done
      echo "::endgroup::"
    done < "$PLAN/${branch}.images"
  done
  return "$fail"
}

case "${1:-}" in
  create)      cmd_create ;;
  verify-arch) cmd_verify_arch ;;
  verify-sbom) cmd_verify_sbom ;;
  sign)        cmd_sign ;;
  move-tags)   cmd_move_tags ;;
  *) echo "usage: fuse.sh create|verify-arch|verify-sbom|sign|move-tags" >&2; exit 2 ;;
esac
