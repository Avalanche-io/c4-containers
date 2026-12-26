#!/usr/bin/env bash
# check-pins.sh            check every pin in this repository's tracked files
# check-pins.sh REF...     check these pins
# check-pins.sh --update   move every pin in this repository to what its tag
#                          names today, and check the result
#
# A pin is an image named by tag and digest, [REGISTRY/]REPO:TAG@sha256:...,
# on any registry that answers the standard registry API (Docker Hub when no
# registry is named, ECR Public, gcr.io, registry.k8s.io, cgr.dev, ...). The
# tag says which tag the pin follows; the digest names the bytes. For each it
# prints, and checks:
#   - the registry serves the pinned digest (a HEAD by digest answers 200
#     with that digest), or it fails: a build could not pull it;
#   - the digest the tag names there today, beside the pin. A pin names
#     fixed bytes, so a tag that has moved is a warning that a newer image
#     is published and the pin can be moved, not a failure;
#   - for Docker's official images and Docker Hub mirrors on ECR Public
#     (public.ecr.aws/docker/library/NAME, public.ecr.aws/vend/OWNER/NAME),
#     also that Docker Hub serves the pin, or it fails: the pin would not be
#     Docker Hub's bytes.
# Only HEAD requests are made, anonymously (a registry that asks for a token
# is asked for an anonymous pull token, as its 401 says), and redirects are
# followed.
#
# A registry that answers no and one that could not be asked are told apart.
# It answered no when it gave a 404, a 403, another digest, or a 401 with no
# way to an anonymous token: the pin is wrong, an error. It could not be
# asked when it gave no answer, a 429 after the retries, a 5xx, or its token
# service refused: a warning, and that check was not made on this run.
# Exit: 1 when a pin is wrong; else 2 when a registry could not be asked;
# else 0. A CI run can pass on 2; a release needs 0.
#
# --update is a release step. It finds the pins in the tracked files (not in
# tests, test data or Markdown), asks each tag's registry what the tag
# names today, and prints each pin old and new. A mirrored official image
# moves to what Docker Hub's tag names, and only once ECR Public serves that
# digest too; one ECR Public does not have yet stays, and is named. All the
# new digests are found before anything is written, so a registry that
# cannot be asked leaves every file as it was, exit 1. With nothing to move
# it writes nothing. It moves the digest of the tag as written: a newer
# release of an image is a new tag, edited by hand, after which --update
# pins it.
# It needs python3 and git: no docker, no login.
exec python3 -I - "$@" <<'PY'
import json, os, re, subprocess, sys, time, urllib.error, urllib.parse, urllib.request

ACCEPT = ",".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])
HUB = "registry-1.docker.io"
# A pin as it is written in a file: not preceded by a name character, so a
# longer name is never cut into one.
FORM = r"(?<![A-Za-z0-9._/:-])(?:[a-z0-9.-]+(?::[0-9]+)?/)?[a-z0-9._-]+(?:/[a-z0-9._-]+)*:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}"
WHERE = [".", ":!*_test.go", ":!**/testdata/**", ":!*.md"]


class Unasked(Exception):
    """A registry that could not be asked: why."""


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


opener = urllib.request.build_opener(NoRedirect)
tokens = {}


def parse(ref):
    """(registry, repo, tag, digest) of a pin, or ValueError."""
    m = re.fullmatch(r"(.+):([A-Za-z0-9._-]+)@(sha256:[0-9a-f]{64})", ref)
    if not m:
        raise ValueError(f"{ref}: not a pin (NAME:TAG@sha256:DIGEST)")
    name, tag, digest = m.groups()
    first, _, rest = name.partition("/")
    if rest and ("." in first or ":" in first or first == "localhost"):
        registry, repo = first, rest
    else:
        registry, repo = HUB, name if "/" in name else "library/" + name
    if registry == "docker.io":
        registry = HUB
    return registry, repo, tag, digest


def token_for(challenge, repo):
    """An anonymous pull token from a Bearer challenge, cached; None when the
    challenge names nowhere to ask for one."""
    params = dict(re.findall(r'(\w+)="([^"]*)"', challenge))
    realm = params.get("realm")
    if not realm:
        return None
    q = {"scope": f"repository:{repo}:pull"}
    if params.get("service"):
        q["service"] = params["service"]
    url = realm + ("&" if "?" in realm else "?") + urllib.parse.urlencode(q)
    if url in tokens:
        return tokens[url]
    try:
        with opener.open(urllib.request.Request(url), timeout=30) as r:
            body = json.load(r)
    except urllib.error.HTTPError as e:
        raise Unasked(f"its token service: HTTP {e.code}")
    except (urllib.error.URLError, OSError, ValueError) as e:
        raise Unasked(f"its token service: {e}")
    tok = body.get("token") or body.get("access_token")
    if not tok:
        raise Unasked("its token service gave no token")
    tokens[url] = tok
    return tok


def head(registry, repo, ref):
    """(status, digest) of a manifest HEAD, following redirects and token
    challenges, with a few patient retries on 429. Unasked when the registry
    did not answer the question."""
    for attempt in range(1, 6):
        url = f"https://{registry}/v2/{repo}/manifests/{ref}"
        auth = None
        for _ in range(8):
            req = urllib.request.Request(url, method="HEAD", headers={"Accept": ACCEPT})
            if auth:
                req.add_header("Authorization", "Bearer " + auth)
            try:
                with opener.open(req, timeout=30) as r:
                    d = r.headers.get("Docker-Content-Digest", "")
                    if not d:
                        raise Unasked(f"HTTP {r.status}, with no digest")
                    return r.status, d
            except urllib.error.HTTPError as e:
                if e.code in (301, 302, 303, 307, 308):
                    nxt = urllib.parse.urljoin(url, e.headers["Location"])
                    if urllib.parse.urlsplit(nxt).netloc != urllib.parse.urlsplit(url).netloc:
                        auth = None
                    url = nxt
                    continue
                if e.code == 401 and not auth:
                    ch = e.headers.get("WWW-Authenticate", "")
                    if not ch.lower().startswith("bearer"):
                        return 401, ""
                    auth = token_for(ch, repo)
                    if not auth:
                        return 401, ""
                    continue
                if e.code == 429:
                    break
                if e.code >= 500:
                    raise Unasked(f"HTTP {e.code}")
                return e.code, ""
            except (urllib.error.URLError, OSError) as e:
                raise Unasked(f"no answer: {getattr(e, 'reason', e)}")
        else:
            raise Unasked("too many redirects")
        if attempt < 5:
            time.sleep(attempt * 5)
    raise Unasked("HTTP 429")


def mirrored(registry, repo):
    """The Docker Hub repository an ECR Public mirror copies, or None."""
    if registry != "public.ecr.aws":
        return None
    if repo.startswith("docker/library/"):
        return "library/" + repo[len("docker/library/"):]
    if repo.startswith("vend/"):
        return repo[len("vend/"):]
    return None


def found():
    """Every pin in the repository, wherever in it this is run from."""
    root = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True).stdout.strip()
    if not root:
        sys.exit("not in a git repository")
    os.chdir(root)
    out = subprocess.run(["git", "grep", "-hoP", FORM, "--", *WHERE], capture_output=True, text=True)
    if out.returncode not in (0, 1):
        sys.exit(out.stderr.strip())
    refs = sorted(set(out.stdout.split()))
    if not refs:
        sys.exit("no pins found in the tracked files")
    return refs


def check(ref):
    """Print the checks of one pin. 1 when it is wrong, else 2 when a
    registry could not be asked, else 0."""
    try:
        registry, repo, tag, pin = parse(ref)
    except ValueError as e:
        print(f"::error::{e}")
        return 1
    print(f"== {registry}/{repo}:{tag} pinned at {pin}")
    results = [compare(registry, registry, repo, tag, pin)]
    hub = mirrored(registry, repo)
    if hub:
        results.append(compare("Docker Hub", HUB, hub, tag, pin))
    return 1 if 1 in results else max(results)


def compare(who, registry, repo, tag, pin):
    """Whether registry serves the pin, and what its tag names today."""
    try:
        c, d = head(registry, repo, pin)
    except Unasked as e:
        print(f"::warning::{who} could not be asked ({e}); {repo}:{tag}@{pin} was not checked there on this run")
        return 2
    print(f"   {who} serves the pin:   HTTP {c} {d}")
    if c != 200 or d != pin:
        print(f"::error::{who} does not serve {repo}@{pin}")
        return 1
    try:
        c, d = head(registry, repo, tag)
    except Unasked as e:
        print(f"::warning::{who} could not be asked ({e}); what {repo}:{tag} names today was not compared on this run")
        return 2
    print(f"   {who}'s {tag} today:    HTTP {c} {d}")
    if c == 200 and d != pin:
        print(f"::warning::a newer {repo}:{tag} is published on {who}: {d}; run .github/check-pins.sh --update")
    return 0


def update():
    refs = found()
    moves, now = {}, []
    for ref in refs:
        try:
            registry, repo, tag, pin = parse(ref)
            hub = mirrored(registry, repo)
            src, src_repo = (HUB, hub) if hub else (registry, repo)
            c, new = head(src, src_repo, tag)
            if c != 200 or not new:
                sys.exit(f"{src} did not say what {src_repo}:{tag} names (HTTP {c}); nothing was changed")
            print(ref.rsplit("@", 1)[0])
            print(f"  old {pin}")
            if new == pin:
                print("  new the same")
                now.append(ref)
                continue
            if hub:
                c, _ = head(registry, repo, new)
                if c == 404:
                    print(f"  new {new} is not on ECR Public yet; the pin stays")
                    now.append(ref)
                    continue
                if c != 200:
                    sys.exit(f"ECR Public did not say whether it serves {new} (HTTP {c}); nothing was changed")
            print(f"  new {new}")
            moved = ref.rsplit("@", 1)[0] + "@" + new
            moves[ref] = moved
            now.append(moved)
        except Unasked as e:
            sys.exit(f"a registry could not be asked about {ref} ({e}); nothing was changed")
    if not moves:
        print("nothing to move")
    else:
        files = subprocess.run(["git", "grep", "-lP", FORM, "--", *WHERE], capture_output=True, text=True).stdout.split()
        for path in files:
            with open(path, newline="") as f:
                old = f.read()
            new = old
            for a, b in moves.items():
                new = new.replace(a, b)
            if new != old:
                with open(path, "w", newline="") as f:
                    f.write(new)
                print("rewrote", path)
    print()
    return now


args = sys.argv[1:]
if args[:1] == ["--update"]:
    refs = update()
elif args:
    refs = args
else:
    refs = found()
results = [check(ref) for ref in refs]
sys.exit(1 if 1 in results else max(results))
PY
