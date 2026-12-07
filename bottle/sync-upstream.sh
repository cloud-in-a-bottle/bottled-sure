#!/usr/bin/env bash
# Merge an upstream Sure release into this fork.
#
#   bottle/sync-upstream.sh <tag>      eg bottle/sync-upstream.sh v2026.12.15
#
# Run it on a fresh branch off main. It makes one merge commit whose parents are our previous main and the upstream
# tag (so upstream stays an ancestor and GitHub keeps counting this as a fork), and whose tree is exactly the upstream
# tag plus the paths in bottle/layer.txt, minus the paths in bottle/removed.txt. Because our packaging only adds files, there is nothing to resolve by hand.
# It also keeps bottle/Dockerfile's RUBY_VERSION in step with .ruby-version and bumps the minor [app] version in
# cloudinabottle.toml.
set -euo pipefail

die() { echo "sync-upstream: $*" >&2; exit 1; }

tag="${1:-}"
[ -n "${tag}" ] || die "usage: bottle/sync-upstream.sh <upstream release tag>"

cd "$(git rev-parse --show-toplevel)"
[ -z "$(git status --porcelain)" ] || die "the working tree is not clean"

git remote get-url upstream >/dev/null 2>&1 || git remote add upstream https://github.com/we-promise/sure.git
git fetch --no-tags upstream "refs/tags/${tag}:refs/tags/${tag}"

if git merge-base --is-ancestor "${tag}" HEAD; then
  echo "HEAD already contains ${tag}"
  exit 0
fi

mapfile -t layer < <(sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e 's#/$##' bottle/layer.txt | grep -v '^$')
for path in "${layer[@]}"; do
  if git cat-file -e "${tag}:${path}" 2>/dev/null; then
    die "upstream ${tag} now has ${path}, which is one of our packaging paths; move ours elsewhere first"
  fi
done

# Record the tag as a parent without touching our tree, then swap in upstream's tree and put our layer back.
git merge --quiet --no-ff --no-commit -s ours -m "Merge upstream Sure ${tag}" "${tag}"
git read-tree -u --reset "${tag}"
git checkout HEAD -- "${layer[@]}"
mapfile -t removed < <(sed -e 's/#.*//' -e 's/[[:space:]]*$//' bottle/removed.txt | grep -v '^$')
for path in "${removed[@]}"; do
  git rm -rqf --ignore-unmatch -- "${path}"
done

ruby_version="$(tr -d '[:space:]' < .ruby-version)"
sed -i -E "s/^ARG RUBY_VERSION=.*/ARG RUBY_VERSION=${ruby_version}/" bottle/Dockerfile

old_version="$(sed -n -E 's/^version = "([0-9]+)\.([0-9]+)\.([0-9]+)"/\1.\2.\3/p' cloudinabottle.toml | head -1)"
IFS=. read -r major minor _ <<< "${old_version}"
new_version="${major}.$((minor + 1)).0"
sed -i -E "0,/^version = \".*\"/s//version = \"${new_version}\"/" cloudinabottle.toml

git add -A -- bottle/Dockerfile cloudinabottle.toml
git commit --quiet --no-edit
echo "Merged ${tag}; app version ${old_version} -> ${new_version} (bump the major instead if installs can't take it unattended)."

# Upstream files bottle/Dockerfile and bottle/start.sh mirror or depend on. Changes here need a look.
watch=(
  Dockerfile bin/docker-entrypoint .ruby-version compose.example.yml
  config/database.yml config/puma.rb config/sidekiq.yml config/initializers/sidekiq.rb config/storage.yml
  config/environments/production.rb lib/allowed_hosts.rb config/routes.rb
  app/controllers/concerns/authentication.rb app/controllers/sessions_controller.rb
  app/controllers/registrations_controller.rb app/models/session.rb app/models/user.rb
)
changed="$(git diff --stat HEAD^1 HEAD -- "${watch[@]}")"
if [ -n "${changed}" ]; then
  echo
  echo "Review these upstream changes against bottle/ and the owner sign-in (git diff HEAD^1 HEAD -- <file>):"
  echo "${changed}"
fi
