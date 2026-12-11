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

        NEEDS_PUSH=true
        if git rev-parse --verify --quiet "refs/remotes/origin/$BRANCH" >/dev/null \
          && [ "$(git rev-parse 'HEAD^{tree}')" = "$(git rev-parse "origin/$BRANCH^{tree}")" ]; then
          echo "Branch $BRANCH is already up to date with these flake updates; skipping build and push."
          NEEDS_PUSH=false
        fi

        if [ "$NEEDS_PUSH" = true ]; then
          echo "Building all x86_64 and aarch64 host configurations..."
          nix --extra-experimental-features 'nix-command flakes' build \
            --no-link \
            --keep-going \
            --no-accept-flake-config \
            .#packages.x86_64-linux.all-x86 \
            .#packages.aarch64-linux.all-aarch64

          echo "Pushing updated branch $BRANCH..."
          git push --force origin "HEAD:refs/heads/$BRANCH"
        fi

        PR_TITLE="flake.lock: Update"
        PR_BODY="$(git log -1 --format='%b')"
        if [ -z "$PR_BODY" ]; then
          PR_BODY="Automated \`flake.lock\` update."
        fi

        EXISTING_PR="$(gh pr list \
          --repo "$REPO" \
          --head "$BRANCH" \
          --base "$BASE_BRANCH" \
          --state open \
          --json number \
          --jq '.[0].number // empty')"

        if [ -n "$EXISTING_PR" ]; then
          echo "Updating existing PR #$EXISTING_PR..."
          gh pr edit "$EXISTING_PR" \
            --repo "$REPO" \
            --title "$PR_TITLE" \
            --body "$PR_BODY"
        else
          echo "Creating PR from $BRANCH into $BASE_BRANCH..."
          gh pr create \
            --repo "$REPO" \
            --base "$BASE_BRANCH" \
            --head "$BRANCH" \
            --title "$PR_TITLE" \
            --body "$PR_BODY"
        fi
      '';
    };
  };
}
