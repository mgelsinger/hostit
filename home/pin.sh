#!/usr/bin/env bash
# Pin an app to one exact image. Run it on your own machine. It edits one line
# of apps/NAME/app.conf and nothing else: you review, commit, sign and push.
#
# Usage: pin.sh [OPTIONS] --source-dir DIR NAME TAG
#
#   --instance DIR     the instance folder (default: the current folder)
#   --source-dir DIR   your own clone of the app's repo. The commit the image
#                      was built from must be there and must be signed by the
#                      key in instance.conf, the same rule the server applies
#   --no-source-check  pin without checking your signature on the source
#                      commit. The image is then only as trustworthy as the
#                      GitHub account
#   --no-provenance    pin even when the image has no build record at all.
#                      Use it only for an image you built yourself
#
# What it does:
#   1. Asks the registry which digest the tag points at.
#   2. Checks the image's build record: that it was built from the repo named
#      in HOSTIT_APP_SOURCE, on a GitHub runner, by an image workflow from a
#      hostit commit that you signed.
#   3. Checks your signature on the source commit, in --source-dir.
#   4. Rewrites HOSTIT_APP_IMAGE to IMAGE:TAG@DIGEST.
#
# Only the parts of a build record that the build itself cannot write are
# trusted: which repo and commit started the run, and which workflow at which
# commit ran. They come from the signing certificate, not from the record's
# own text.
#
# Needs docker (for the lookup) and gh, the GitHub CLI (for the record).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../bootstrap/lib/common.sh
. "$HERE/../bootstrap/lib/common.sh"
# shellcheck source=../stacks/app/lib.sh
. "$HERE/../stacks/app/lib.sh"

# The hostit clone this script is part of. The tests point it elsewhere.
PRODUCT="${HOSTIT_PIN_PRODUCT_DIR:-$(cd "$HERE/.." && pwd)}"

INST="."
SRC_DIR=""
PROVENANCE=1
SOURCE_CHECK=1
ARGS=()

while [ "$#" -gt 0 ]; do
	case "$1" in
	--instance)
		[ "$#" -ge 2 ] || die "$1 needs a value"
		INST="$2"
		shift
		;;
	--source-dir)
		[ "$#" -ge 2 ] || die "$1 needs a value"
		SRC_DIR="$2"
		shift
		;;
	--no-source-check) SOURCE_CHECK=0 ;;
	--no-provenance) PROVENANCE=0 ;;
	-h | --help)
		sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
		exit 0
		;;
	-*) die "unknown option: $1" ;;
	*) ARGS+=("$1") ;;
	esac
	shift
done

[ "${#ARGS[@]}" -eq 2 ] || die "usage: pin.sh [OPTIONS] --source-dir DIR NAME TAG (see --help)"
NAME="${ARGS[0]}"
TAG="${ARGS[1]}"
valid_app_name "$NAME" || die "'$NAME' is not an app name"
[[ "$TAG" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]] || die "'$TAG' is not an image tag"
CONF="$INST/apps/$NAME/app.conf"
[ -r "$INST/instance.conf" ] || die "no instance.conf in $INST. Run this in the instance folder, or pass --instance DIR"
app_parse "$CONF" || die "apps/$NAME/app.conf: ${APP_PARSE_ERRORS//$'\n'/; }"
app_defaults
if [ "$PROVENANCE" -eq 1 ] && [ "$SOURCE_CHECK" -eq 1 ] && [ -z "$SRC_DIR" ]; then
	die "pass --source-dir DIR, your clone of the app's repo, so your signature on the source commit can be checked. See --help for the ways to skip that"
fi

# The image without its tag and digest.
repo="${HOSTIT_APP_IMAGE:-}"
repo="${repo%@*}"
case "${repo##*/}" in
*:*) repo="${repo%:*}" ;;
esac
[ -n "$repo" ] || die "apps/$NAME/app.conf has no HOSTIT_APP_IMAGE to take the image name from"

command -v docker >/dev/null 2>&1 || die "docker is needed to look the digest up"
# The plain listing is read, not a --format template: older versions of the
# tool print the listing whatever the template says.
digest="$(docker buildx imagetools inspect "$repo:$TAG" 2>/dev/null | tr -d '\r' | sed -n 's/^Digest:[[:space:]]*//p' | head -n 1)" || true
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || die "could not find $repo:$TAG in the registry. Is the tag pushed, and is docker signed in to the registry if the image is private?"
info "$repo:$TAG is $digest"
pinned="$repo:$TAG@$digest"
valid_image_ref "$pinned" || die "'$pinned' is not an image name hostit deploy would accept. Nothing was changed"

# owner_signed DIR COMMIT: true when the commit is signed by the key in
# instance.conf.
HOSTIT_SIGNERS=""
owner_signed() {
	if [ -z "$HOSTIT_SIGNERS" ]; then
		HOSTIT_SIGNERS="$(mktemp)"
		trap 'rm -f "$HOSTIT_SIGNERS"' EXIT
		printf '%s namespaces="git" %s\n' "$HOSTIT_SIGNER_PRINCIPAL" "$(cut -d' ' -f1,2 <<<"$HOSTIT_SIGNING_PUBKEY")" >"$HOSTIT_SIGNERS"
	fi
	verify_commit "$1" "$2"
}

if [ "$PROVENANCE" -eq 1 ]; then
	[ -n "$HOSTIT_APP_SOURCE" ] || die "HOSTIT_APP_SOURCE is empty in apps/$NAME/app.conf, so there is no repo to check the image against. Set it to owner/repo, or pass --no-provenance for an image you built yourself"
	command -v gh >/dev/null 2>&1 || die "gh, the GitHub CLI, is needed to check the build record"
	load_conf "$INST/instance.conf"
	[[ "${HOSTIT_REPO_PRODUCT:-}" =~ ^git@github\.com:(.+)\.git$ ]] || die "HOSTIT_REPO_PRODUCT in instance.conf is not a GitHub repo"
	signer="${BASH_REMATCH[1]}"

	# gh checks the record's signature and that the run came from this source
	# repo and a workflow in this hostit repo. The two commits are then read
	# from the certificate, one line per record.
	# --source-ref ties the record to this tag: without it, a registry tag
	# moved onto an older build would pass as the new release.
	if ! records="$(gh attestation verify "oci://$repo@$digest" --repo "$HOSTIT_APP_SOURCE" --signer-repo "$signer" \
		--source-ref "refs/tags/$TAG" --deny-self-hosted-runners --format json \
		--jq '.[].verificationResult.signature.certificate | [.sourceRepositoryDigest, .buildSignerDigest] | join(" ")' 2>&1)"; then
		printf '%s\n' "$records" | tail -n 3 >&2
		die "no valid build record says this image was built from tag $TAG of $HOSTIT_APP_SOURCE by an image workflow in $signer. Nothing was changed. Records are not offered for every kind of repo: see docs/apps.md, then build the image yourself and pass --no-provenance if that applies"
	fi
	records="$(printf '%s\n' "$records" | tr -d '\r' | grep -v '^[[:space:]]*$' | sort -u)" || true
	[ -n "$records" ] || die "the build record names no commits where this script looks. Nothing was changed"
	[ "$(wc -l <<<"$records")" -eq 1 ] || die "this image has build records from more than one run. Nothing was changed. Release a fresh tag and pin that"
	[[ "$records" =~ ^([0-9a-f]{40})\ ([0-9a-f]{40})$ ]] || die "the build record names no commits where this script looks. Nothing was changed"
	commit="${BASH_REMATCH[1]}"
	workflow_commit="${BASH_REMATCH[2]}"
	info "build record: built from $HOSTIT_APP_SOURCE at commit ${commit:0:12}"

	# The workflow that built it must be one the owner signed. Anyone who can
	# push to the hostit repo can add a workflow there, but cannot sign it.
	git -C "$PRODUCT" cat-file -e "$workflow_commit^{commit}" 2>/dev/null ||
		die "the image workflow ran from hostit commit ${workflow_commit:0:12}, which this clone ($PRODUCT) does not have. Fetch here first. If it is still missing, the workflow was not yours. Nothing was changed"
	owner_signed "$PRODUCT" "$workflow_commit" ||
		die "the image workflow ran from hostit commit ${workflow_commit:0:12}, which is not signed by the key in instance.conf. Nothing was changed"
	info "the image workflow ran from a hostit commit you signed"

	if [ "$SOURCE_CHECK" -eq 1 ]; then
		git -C "$SRC_DIR" cat-file -e "$commit^{commit}" 2>/dev/null || die "$SRC_DIR does not have commit ${commit:0:12}. Fetch there first. Nothing was changed"
		owner_signed "$SRC_DIR" "$commit" || die "source commit ${commit:0:12} is not signed by the key in instance.conf. Nothing was changed"
		# The tag in the owner's own clone is the one thing about the tag
		# that nobody else can move.
		[ "$(git -C "$SRC_DIR" rev-parse -q --verify "refs/tags/$TAG^{commit}" 2>/dev/null || true)" = "$commit" ] ||
			die "tag $TAG in $SRC_DIR does not point at commit ${commit:0:12}, the one the image was built from. Nothing was changed"
		info "the source commit carries your signature and is your tag $TAG"
	else
		warn "your signature on source commit ${commit:0:12} was not checked, as asked"
	fi
else
	warn "the build record was not checked, as asked. Only do this for an image you built yourself"
fi

tmp="$(mktemp)"
found=0
while IFS= read -r line || [ -n "$line" ]; do
	if [[ "$line" =~ ^HOSTIT_APP_IMAGE= ]]; then
		printf 'HOSTIT_APP_IMAGE="%s"\n' "$pinned"
		found=1
	else
		printf '%s\n' "$line"
	fi
done <"$CONF" >"$tmp"
[ "$found" -eq 1 ] || {
	rm -f "$tmp"
	die "apps/$NAME/app.conf has no HOSTIT_APP_IMAGE line"
}
cat "$tmp" >"$CONF"
rm -f "$tmp"
info "apps/$NAME/app.conf now pins $repo:$TAG@${digest:0:19}..."
info "review the change, then commit, sign and push"
