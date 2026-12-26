#!/bin/bash
# Replaces a results branch with the files in the current folder.
set -e
git init -q -b "$1"
git add -A
git -c user.name=build -c user.email=build@users.noreply.github.com commit -qm "Results for $GITHUB_SHA"
git push -qf "https://x-access-token:$2@github.com/$GITHUB_REPOSITORY" "$1"
