import Foundation

/// Runs only on the user's confirmed move. Use the box's package caches and keep
/// install output out of the control channel (private registries can print tokens).
enum MoveDependencies {
    static let install = #"""
    install_deps() {
      manager="$1"
      shift
      command -v "$manager" >/dev/null 2>&1 || fail "$manager is missing on the box"
      CI=1 "$manager" "$@" </dev/null >"$scratch/install.log" 2>&1 || fail "$manager dependency installation failed on the box. Check the lockfile and registry access"
    }
    # Prefer the box's package cache but allow a missing package to download in the same
    # invocation. Retrying an offline install could run lifecycle scripts twice.
    if [ -f package.json ]; then
      if [ -f pnpm-lock.yaml ]; then install_deps pnpm install --frozen-lockfile --prefer-offline
      elif [ -f bun.lock ] || [ -f bun.lockb ]; then install_deps bun install --frozen-lockfile
      elif [ -f yarn.lock ]; then
        case "$(yarn --version 2>/dev/null)" in
          1.*) install_deps yarn install --frozen-lockfile --prefer-offline ;;
          *) install_deps yarn install --immutable ;;
        esac
      elif [ -f package-lock.json ] || [ -f npm-shrinkwrap.json ]; then install_deps npm ci --no-audit --no-fund --prefer-offline
      fi
    fi
    if [ -f uv.lock ]; then
      install_deps uv sync --frozen
    elif [ -f requirements.txt ]; then
      install_deps python3 -m venv .venv
      install_deps .venv/bin/python -m pip install -r requirements.txt
    fi
    if [ -f go.mod ]; then install_deps go mod download; fi
    if [ -f Cargo.lock ] && [ -f Cargo.toml ]; then install_deps cargo fetch --locked; fi

    """#
}
