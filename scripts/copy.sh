#!/usr/bin/env bash
set -euo pipefail

script_dir=$(realpath "$(dirname "$0")")

# Navigate up one directory to reach the parent directory
parent_dir=$(dirname "$script_dir")

# Source directories
typechain_types_dir="$parent_dir/typechain"

if [ ! -d "$typechain_types_dir" ]; then
    echo "Error: missing TypeChain directory '$typechain_types_dir'. Run 'npm run compile:hardhat' first." >&2
    exit 1
fi

# Destination directory
package_dir="$parent_dir/wxtm-bridge-contracts-typechain"

# Remove stale generated TypeChain files and previous compiled JS/d.ts outputs before copying
rm -rf "$package_dir/typechain"
rm -f "$package_dir/index.js" "$package_dir/index.d.ts" \
    "$package_dir"/deployments/*.js "$package_dir"/deployments/*.d.ts \
    "$package_dir"/utils/*.js "$package_dir"/utils/*.d.ts

cp -r "$typechain_types_dir" "$package_dir"

# Strip Hardhat runtime augmentation so consumers do not require @nomiclabs/hardhat-ethers or hardhat
rm -f "$package_dir/typechain/hardhat.d.ts"
