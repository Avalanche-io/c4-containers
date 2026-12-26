#!/usr/bin/env bash
# check-pins.sh REF...     check these pins
# check-pins.sh --update   move every pin in this repository to what its tag
#                          names today, and check the result
#
# Each REF is an image pinned by digest on ECR Public, as the Dockerfiles
# and the workflow name it: public.ecr.aws/docker/library/NAME:TAG@sha256:...
# (Docker's own publication of its official images) or
# public.ecr.aws/vend/OWNER/NAME:TAG@sha256:... (a mirror of a Docker Hub
# image). For each it prints, and checks:
#   - ECR Public serves the pinned digest (a HEAD by digest answers 200),
#     or it fails: the build could not pull it;
#   - Docker Hub serves the pinned digest too, or it fails: the pin would
#     not be Docker Hub's bytes;
#   - the digest each serves for TAG today, beside the pin. A pin names fixed
#     bytes, so a tag that has moved is a warning that a newer image is
#     published and the pin can be bumped, not a failure.
# Only HEAD requests are made, which do not count against Docker Hub's pull
# limit. When Docker Hub refuses (429 on its token or a manifest), that is
# a warning and the comparison with it is skipped. It exits 1 when a check
# fails.
#
# --update is a release step. It finds the pins in every tracked file, asks
# Docker Hub what each tag names today, and prints each pin old and new. It
# moves a pin only to a digest ECR Public serves too; one ECR Public does
# not have yet stays, and is named. All the new digests are found before
# anything is written, so a registry that cannot be asked leaves every file
# as it was, exit 1. With nothing to move it writes nothing. It moves the
# digest of the tag as written: a newer Go or Alpine is a new tag, edited by
# hand, after which --update pins it.
# It needs curl, python3 and git: no docker, no login.
set -u
accept='application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json'
fail=0

# token REGISTRY REPO: an anonymous pull token, or nothing (with the HTTP
# status on stderr) when the registry refuses.
token() {
  local url
  case $1 in
    hub) url="https://auth.docker.io/token?service=registry.docker.io&scope=repository:$2:pull" ;;
    ecr) url="https://public.ecr.aws/token/?scope=repository:$2:pull" ;;
  esac
  local body code
  body=$(curl -sS -w '\n%{http_code}' "$url") || return 1
  code=${body##*$'\n'}
  if [ "$code" != 200 ]; then echo "token HTTP $code" >&2; return 1; fi
  printf '%s' "${body%$'\n'*}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])'
}

# head HOST REPO REF TOKEN: "<status> <digest>" for a manifest HEAD, with a
# few patient retries on 429 (ECR Public throttles bursts too).
head_ref() {
  local out code dig try
  for try in 1 2 3 4 5; do
    out=$(curl -sS -o /dev/null -D - -I -H "Authorization: Bearer $4" -H "Accept: $accept" "https://$1/v2/$2/manifests/$3" | tr -d '\r')
    code=$(printf '%s\n' "$out" | awk 'NR==1{print $2}')
    dig=$(printf '%s\n' "$out" | awk -F': ' 'tolower($1)=="docker-content-digest"{print $2}')
    [ "$code" = 429 ] || break
    sleep $((try * 5))
  done
  echo "$code $dig"
}

# parse REF: sets name, pin, ecr_repo, tag and hub_repo, or fails.
parse() {
  name=${1%@*}; pin=${1#*@}
  local repo_tag=${name#public.ecr.aws/}
  ecr_repo=${repo_tag%:*}; tag=${repo_tag##*:}
  case $ecr_repo in
    docker/library/*) hub_repo=library/${ecr_repo#docker/library/} ;;
    vend/*) hub_repo=${ecr_repo#vend/} ;;
    *) echo "::error::$1: not a pin this script knows how to check"; return 1 ;;
  esac
}

if [ "${1:-}" = --update ]; then
  cd "$(git rev-parse --show-toplevel)" || exit 1
  form='public\.ecr\.aws/(docker/library|vend)/[A-Za-z0-9._/-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}'
  refs=$(git grep -hoE "$form" | sort -u)
  [ -n "$refs" ] || { echo "no pins found in the tracked files" >&2; exit 1; }
  moves=() now=()
  while read -r ref; do
    parse "$ref" || exit 1
    ht=$(token hub "$hub_repo") && et=$(token ecr "$ecr_repo") ||
      { echo "a registry refused a token for $name; nothing was changed" >&2; exit 1; }
    read -r c new < <(head_ref registry-1.docker.io "$hub_repo" "$tag" "$ht")
    if [ "$c" != 200 ] || [ -z "$new" ]; then
      echo "Docker Hub did not say what $hub_repo:$tag names (HTTP $c); nothing was changed" >&2; exit 1
    fi
    echo "$name"
    echo "  old $pin"
    if [ "$new" = "$pin" ]; then echo "  new the same"; now+=("$ref"); continue; fi
    read -r c d < <(head_ref public.ecr.aws "$ecr_repo" "$new" "$et")
    case $c in
      200) echo "  new $new"; moves+=("$ref" "$name@$new"); now+=("$name@$new") ;;
      404) echo "  new $new is not on ECR Public yet; the pin stays"; now+=("$ref") ;;
      *) echo "ECR Public did not say whether it serves $new (HTTP $c); nothing was changed" >&2; exit 1 ;;
    esac
  done <<< "$refs"
  if [ ${#moves[@]} = 0 ]; then
    echo "nothing to move"
  else
    git grep -lE "$form" | python3 -c '
import sys
moves = dict(zip(sys.argv[1::2], sys.argv[2::2]))
for path in sys.stdin.read().splitlines():
    with open(path, newline="") as f:
        old = f.read()
    new = old
    for a, b in moves.items():
        new = new.replace(a, b)
    if new != old:
        with open(path, "w", newline="") as f:
            f.write(new)
        print("rewrote", path)
' "${moves[@]}" || exit 1
  fi
  echo
  set -- "${now[@]}"
fi

for ref in "$@"; do
  parse "$ref" || { fail=1; continue; }
  echo "== $ecr_repo:$tag pinned at $pin (Docker Hub: $hub_repo:$tag)"

  if et=$(token ecr "$ecr_repo"); then
    read -r c d < <(head_ref public.ecr.aws "$ecr_repo" "$pin" "$et")
    echo "   ECR Public serves the pin:        HTTP $c ${d:-}"
    [ "$c" = 200 ] && [ "$d" = "$pin" ] || { echo "::error::ECR Public does not serve $ecr_repo@$pin"; fail=1; }
    read -r c d < <(head_ref public.ecr.aws "$ecr_repo" "$tag" "$et")
    echo "   ECR Public's $tag today:          HTTP $c ${d:-}"
    if [ "$c" = 200 ] && [ "$d" != "$pin" ]; then
      echo "::warning::a newer $ecr_repo:$tag is published on ECR Public: $d; run .github/check-pins.sh --update"
    fi
  else
    echo "::error::ECR Public refused a token for $ecr_repo"; fail=1
  fi

  if ht=$(token hub "$hub_repo" 2>/tmp/hub-token.err); then
    read -r c d < <(head_ref registry-1.docker.io "$hub_repo" "$pin" "$ht")
    echo "   Docker Hub serves the pin:        HTTP $c ${d:-}"
    if [ "$c" = 429 ]; then
      echo "::warning::Docker Hub refused (429); the pin was not compared with it on this run"
    elif [ "$c" != 200 ] || [ "$d" != "$pin" ]; then
      echo "::error::Docker Hub does not serve $hub_repo@$pin"; fail=1
    fi
    read -r c d < <(head_ref registry-1.docker.io "$hub_repo" "$tag" "$ht")
    echo "   Docker Hub's $tag today:          HTTP $c ${d:-}"
    if [ "$c" = 200 ] && [ "$d" != "$pin" ]; then
      echo "::warning::a newer $hub_repo:$tag is published on Docker Hub: $d; run .github/check-pins.sh --update"
    elif [ "$c" = 429 ]; then
      echo "::warning::Docker Hub refused (429); the tag was not compared with the pin on this run"
    fi
  else
    echo "::warning::Docker Hub refused a token ($(cat /tmp/hub-token.err)); the pin was not compared with it on this run"
  fi
done
exit $fail
