#!/usr/bin/env bash
# Sourced at the top of a fake `gh` in tests. Refuses to work the way the real gh does when it is told no repo
# (no GH_REPO) and the current folder is not a git repo, so a script that forgets the repo fails its test.
# Calls that name the repo themselves (-R / --repo, or an api path) are fine.
case " $* " in *" -R "*|*" --repo "*|*" api "*) ;; *)
  if [ -z "$GH_REPO" ] && ! git rev-parse --git-dir >/dev/null 2>&1; then
    echo "fatal: not a git repository (or any of the parent directories): .git" >&2; exit 1
  fi ;;
esac
