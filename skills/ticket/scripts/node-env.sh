# shellcheck shell=bash
# node-env.sh: source from a repo or worktree directory before any Node command:
#   . node-env.sh && npm run lint
# Loads nvm (non-interactive shells don't read ~/.zshrc) and selects the
# version in the repo's .nvmrc, so local checks run on the Node that CI uses.
# Without nvm it leaves PATH alone. Fails if npm still isn't available.
if [ -s "${NVM_DIR:-$HOME/.nvm}/nvm.sh" ]; then
  export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
  # shellcheck disable=SC1091
  . "$NVM_DIR/nvm.sh" --no-use
  if [ -f .nvmrc ]; then
    nvm use --silent >/dev/null 2>&1 \
      || { echo "node-env: nvm can't use the version in $(pwd)/.nvmrc ($(cat .nvmrc)); install it with: nvm install" >&2; return 1; }
  else
    nvm use --silent default >/dev/null 2>&1 || nvm use --silent node >/dev/null 2>&1 || true
  fi
fi
command -v npm >/dev/null 2>&1 || { echo "node-env: npm not found (install Node, or nvm)" >&2; return 1; }
