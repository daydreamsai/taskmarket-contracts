#!/usr/bin/env bash
# Testnet simulation only (docs/runbooks/dreams-burn-testnet-smoke.md): builds the dreams-burn
# program with the `any-mint` feature and deploys it to Solana devnet, so it burns a mock DREAMS
# mint.
#
#   deploy-dreams-burn-devnet.sh <devnet|localnet>
#
# The build runs in a scratch copy of this workspace whose `declare_id!` is the program keypair's
# address; the repository's source, its placeholder id and the mainnet (default-feature,
# verifiable) build are never touched. The script refuses mainnet-beta, and refuses an RPC whose
# genesis hash is not devnet's (or, for localnet, is mainnet-beta's).
#
# Environment:
#   SOLANA_DEPLOYER_KEYPAIR  fee payer and upgrade authority, outside the repository
#   SOLANA_PROGRAM_KEYPAIR   the devnet program id keypair, outside the repository
#   SOLANA_RPC_URL           RPC endpoint; defaults to the cluster's public endpoint
#   DRY_RUN                  any value but empty, 0 or false prints the deploy instead of running it
set -euo pipefail
cd "$(dirname "$0")/.."
SOLANA_ROOT="$(pwd -P)"
REPO_ROOT="$(cd ../../.. && pwd -P)"

DEVNET_GENESIS=EtWTRABZaYq6iMfeYKouRu166VU2xqa1wcaWoxPkrZBG
MAINNET_GENESIS=5eykt4UsFv8P8NJdTREpY1vzqKqZKvdpKuc147dKw2Ad

fail() {
  echo "Error: $1" >&2
  exit 1
}

CLUSTER="${1:-}"
case "$CLUSTER" in
  devnet) URL="${SOLANA_RPC_URL:-https://api.devnet.solana.com}" ;;
  localnet) URL="${SOLANA_RPC_URL:-http://127.0.0.1:8899}" ;;
  mainnet-beta) fail "the any-mint build is refused on mainnet-beta; mainnet deploys the default-feature verifiable build" ;;
  *) fail "usage: deploy-dreams-burn-devnet.sh <devnet|localnet>" ;;
esac

GENESIS="$(solana genesis-hash --url "$URL")"
[ "$GENESIS" != "$MAINNET_GENESIS" ] || fail "$URL is mainnet-beta; refusing the any-mint build"
if [ "$CLUSTER" = devnet ] && [ "$GENESIS" != "$DEVNET_GENESIS" ]; then
  fail "$URL reports genesis $GENESIS, not devnet's $DEVNET_GENESIS"
fi

keypair() {
  local var="$1" value="${!1:-}"
  [ -n "$value" ] || fail "$var must be set to a keypair file outside the repository"
  [ -f "$value" ] || fail "$var does not name a file: $value"
  local real
  real="$(cd "$(dirname "$value")" && pwd -P)/$(basename "$value")"
  case "$real" in "$REPO_ROOT"/*) fail "$var points inside the repository; keep keypairs outside it" ;; esac
  printf '%s' "$real"
}
DEPLOYER="$(keypair SOLANA_DEPLOYER_KEYPAIR)"
PROGRAM_KP="$(keypair SOLANA_PROGRAM_KEYPAIR)"
PROGRAM_ID="$(solana-keygen pubkey "$PROGRAM_KP")"

SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
tar -C "$SOLANA_ROOT" --exclude=./target -cf - . | tar -C "$SCRATCH" -xf -
sed -i.bak "s/^declare_id!(\"[1-9A-HJ-NP-Za-km-z]*\");/declare_id!(\"$PROGRAM_ID\");/" \
  "$SCRATCH/programs/dreams-burn/src/lib.rs"
grep -q "declare_id!(\"$PROGRAM_ID\")" "$SCRATCH/programs/dreams-burn/src/lib.rs" ||
  fail "could not set declare_id! in the scratch copy"

echo "Building dreams-burn (any-mint) for $PROGRAM_ID"
(cd "$SCRATCH" && cargo build-sbf --manifest-path programs/dreams-burn/Cargo.toml --features any-mint)
SO="$SCRATCH/target/deploy/dreams_burn.so"
[ -f "$SO" ] || fail "the build did not produce $SO"

case "$(printf '%s' "${DRY_RUN:-}" | tr '[:upper:]' '[:lower:]')" in
  '' | 0 | false)
    solana program deploy "$SO" --program-id "$PROGRAM_KP" \
      --keypair "$DEPLOYER" --upgrade-authority "$DEPLOYER" --url "$URL"
    ;;
  *) echo "DRY RUN: solana program deploy $SO --program-id <program keypair> --url $URL" ;;
esac
echo "DREAMS_BURN_SOLANA_PROGRAM_ID=$PROGRAM_ID"
