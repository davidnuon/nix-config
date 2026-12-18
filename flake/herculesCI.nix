{
  nixpkgs,
  nixbot,
  ...
}: {primaryRepo, ...}: let
  pkgs = nixpkgs.legacyPackages.x86_64-linux;
  inherit (nixbot.lib.effects {inherit pkgs;}) mkEffect;

  repo =
    if primaryRepo.owner != null
    then "${primaryRepo.owner}/${primaryRepo.name}"
    else "davidnuon/nix-config";
  baseBranch =
    if primaryRepo.branch != null
    then primaryRepo.branch
    else "main";
  updateBranch = "update-flakes";
in {
  onSchedule.update-flakes = {
    # Mondays at 11:00 UTC (3:00 AM PST / 4:00 AM PDT)
    when = {
      dayOfWeek = ["Mon"];
      hour = 11;
      minute = 0;
    };

    outputs.effects.update-flakes = mkEffect {
      name = "update-flakes";
      secretsMap.github = "github";
      inputs = [
        pkgs.git
        pkgs.nix
        pkgs.gh
        pkgs.python3
      ];
      effectScript = ''
        set -euo pipefail

        export SSL_CERT_FILE="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
        export GIT_SSL_CAINFO="$SSL_CERT_FILE"

        TOKEN="$(readSecretString github .token)"
        export GH_TOKEN="$TOKEN"

        export GIT_AUTHOR_NAME="nixbot"
        export GIT_AUTHOR_EMAIL="nixbot@localhost"
        export GIT_COMMITTER_NAME="nixbot"
        export GIT_COMMITTER_EMAIL="nixbot@localhost"

        printf 'https://x-access-token:%s@github.com\n' "$TOKEN" > "$HOME/.git-credentials"
        chmod 600 "$HOME/.git-credentials"
        git config --global credential.helper store

        mkdir -p "$HOME/.config/nix"
        printf 'access-tokens = github.com=%s\n' "$TOKEN" >> "$HOME/.config/nix/nix.conf"

        REPO="${repo}"
        BASE_BRANCH="${baseBranch}"
        BRANCH="${updateBranch}"

        set_status() {
          local sha="$1"
          local context="$2"
          local state="$3"
          local description="$4"
          gh api \
            --method POST \
            "repos/$REPO/statuses/$sha" \
            -f state="$state" \
            -f context="$context" \
            -f description="$description" >/dev/null
        }

        get_status() {
          local sha="$1"
          local context="$2"
          gh api "repos/$REPO/commits/$sha/status" \
            --jq "[.statuses[] | select(.context == \"$context\") | .state][0] // empty" \
            2>/dev/null || true
        }

        upsert_pr() {
          local title="$1"
          local body="$2"
          local existing_pr
          existing_pr="$(gh pr list \
            --repo "$REPO" \
            --head "$BRANCH" \
            --base "$BASE_BRANCH" \
            --state open \
            --json number \
            --jq '.[0].number // empty')"

          if [ -n "$existing_pr" ]; then
            echo "Updating existing PR #$existing_pr..."
            gh pr edit "$existing_pr" \
              --repo "$REPO" \
              --title "$title" \
              --body "$body"
          else
            echo "Creating PR from $BRANCH into $BASE_BRANCH..."
            gh pr create \
              --repo "$REPO" \
              --base "$BASE_BRANCH" \
              --head "$BRANCH" \
              --title "$title" \
              --body "$body"
          fi
        }

        render_pr_body() {
          local x86_status="$1"
          local aarch64_status="$2"
          python3 "${./format-flake-update.py}" \
            --old-lock "$OLD_LOCK" \
            --new-lock "$NEW_LOCK" \
            --cache-file "$COMMIT_CACHE" \
            --x86-status "$x86_status" \
            --aarch64-status "$aarch64_status"
        }

        echo "Cloning $REPO..."
        git clone "https://github.com/$REPO.git" repo
        cd repo

        git checkout -B "$BRANCH" "origin/$BASE_BRANCH"
        BEFORE="$(git rev-parse HEAD)"

        echo "Running nix flake update..."
        nix --extra-experimental-features 'nix-command flakes' flake update \
          --no-accept-flake-config \
          --commit-lock-file \
          --commit-lockfile-summary "flake.lock: Update"

        AFTER="$(git rev-parse HEAD)"
        if [ "$BEFORE" = "$AFTER" ]; then
          echo "No flake.lock updates available."
          exit 0
        fi

        TMP_DIR="$(mktemp -d)"
        trap 'rm -rf "$TMP_DIR"' EXIT
        OLD_LOCK="$TMP_DIR/old-flake.lock"
        NEW_LOCK="$TMP_DIR/new-flake.lock"
        COMMIT_CACHE="$TMP_DIR/commit-cache.json"
        git show "$BEFORE:flake.lock" > "$OLD_LOCK"
        git show "$AFTER:flake.lock" > "$NEW_LOCK"

        PR_TITLE="flake.lock: Update"

        NEEDS_PUSH=true
        if git rev-parse --verify --quiet "refs/remotes/origin/$BRANCH" >/dev/null \
          && [ "$(git rev-parse 'HEAD^{tree}')" = "$(git rev-parse "origin/$BRANCH^{tree}")" ]; then
          echo "Branch $BRANCH is already up to date with these flake updates; skipping build and push."
          NEEDS_PUSH=false
        fi

        if [ "$NEEDS_PUSH" = true ]; then
          echo "Pushing updated branch $BRANCH..."
          git push --force origin "HEAD:refs/heads/$BRANCH"
          TARGET_SHA="$AFTER"

          set_status "$TARGET_SHA" "nixbot/all-x86" "pending" "Building x86_64-linux host configurations..." \
            || echo "Warning: failed to post pending status for nixbot/all-x86" >&2
          set_status "$TARGET_SHA" "nixbot/all-aarch64" "pending" "Building aarch64-linux host configurations..." \
            || echo "Warning: failed to post pending status for nixbot/all-aarch64" >&2

          PR_BODY="$(render_pr_body "pending" "pending")"
          upsert_pr "$PR_TITLE" "$PR_BODY"

          echo "Building all x86_64 and aarch64 host configurations..."
          set +e
          nix --extra-experimental-features 'nix-command flakes' build \
            --no-link \
            --keep-going \
            --no-write-lock-file \
            --no-accept-flake-config \
            .#packages.x86_64-linux.all-x86 &
          X86_PID=$!

          nix --extra-experimental-features 'nix-command flakes' build \
            --no-link \
            --keep-going \
            --no-write-lock-file \
            --no-accept-flake-config \
            .#packages.aarch64-linux.all-aarch64 &
          AARCH64_PID=$!

          wait "$X86_PID"
          X86_RC=$?
          wait "$AARCH64_PID"
          AARCH64_RC=$?
          set -e

          if [ "$X86_RC" -eq 0 ]; then
            X86_STATE="success"
            X86_DESC="All x86_64-linux host configurations built"
          else
            X86_STATE="failure"
            X86_DESC="Failed to build x86_64-linux host configurations"
          fi

          if [ "$AARCH64_RC" -eq 0 ]; then
            AARCH64_STATE="success"
            AARCH64_DESC="All aarch64-linux host configurations built"
          else
            AARCH64_STATE="failure"
            AARCH64_DESC="Failed to build aarch64-linux host configurations"
          fi

          echo "Updating GitHub commit statuses on $TARGET_SHA (x86=$X86_STATE, aarch64=$AARCH64_STATE)..."
          STATUS_RC=0
          set_status "$TARGET_SHA" "nixbot/all-x86" "$X86_STATE" "$X86_DESC" || STATUS_RC=$?
          set_status "$TARGET_SHA" "nixbot/all-aarch64" "$AARCH64_STATE" "$AARCH64_DESC" || STATUS_RC=$?

          PR_BODY="$(render_pr_body "$X86_STATE" "$AARCH64_STATE")"
          upsert_pr "$PR_TITLE" "$PR_BODY"

          if [ "$STATUS_RC" -ne 0 ]; then
            echo "Failed to update GitHub commit status (ensure github token has commit statuses:write / repo:status permission)." >&2
            exit 1
          fi

          if [ "$X86_RC" -ne 0 ] || [ "$AARCH64_RC" -ne 0 ]; then
            echo "Build failed (x86=$X86_RC, aarch64=$AARCH64_RC)." >&2
            exit 1
          fi
        else
          TARGET_SHA="$(git rev-parse "origin/$BRANCH")"
          X86_STATE="$(get_status "$TARGET_SHA" "nixbot/all-x86")"
          if [ -z "$X86_STATE" ]; then
            X86_STATE="skipped"
          fi
          AARCH64_STATE="$(get_status "$TARGET_SHA" "nixbot/all-aarch64")"
          if [ -z "$AARCH64_STATE" ]; then
            AARCH64_STATE="skipped"
          fi

          PR_BODY="$(render_pr_body "$X86_STATE" "$AARCH64_STATE")"
          upsert_pr "$PR_TITLE" "$PR_BODY"
        fi
      '';
    };
  };
}
