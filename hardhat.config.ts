// SPDX-License-Identifier: UNLICENSED
import hardhatKeystore from "@nomicfoundation/hardhat-keystore";
import hardhatToolboxViemPlugin from "@nomicfoundation/hardhat-toolbox-viem";
import { defineConfig } from "hardhat/config";

// One compiler setting for both profiles: tests run on exactly the bytecode that gets deployed.
// No metadata hash: solc metadata includes each compile job's remappings, so with it the same source compiles to
// different bytecode depending on job grouping. Without it, every codehash and CREATE2 address is reproducible from the
// source at a tag. Mirrored in foundry.toml; `npm run verify:reproducible` checks Hardhat and forge agree.
const compiler = {
  version: "0.8.30",
  settings: {
    evmVersion: "cancun",
    optimizer: {
      enabled: true,
      runs: 200,
    },
    metadata: {
      bytecodeHash: "none" as const,
    },
  },
};

export default defineConfig({
  plugins: [hardhatToolboxViemPlugin, hardhatKeystore],
  // The mocks live with the tests and are still sources: the Node tests deploy them by name. Every `.sol` file under
  // `test/` that is not under a sources path is a Solidity test.
  paths: { sources: ["contracts", "test/mocks"] },
  networks: {
    // The deployment tests give each function its own key, and there are more of them than the default twenty.
    default: { type: "edr-simulated", accounts: { count: 24 } },
  },
  solidity: {
    // Hardhat emits artifacts only for project sources; a governance test deploys OZ's own timelock by name.
    npmFilesToBuild: ["@openzeppelin/contracts/governance/TimelockController.sol"],
    profiles: {
      default: compiler,
      production: compiler,
    },
  },
  test: {
    solidity: {
      profiles: {
        default: { fuzz: { runs: 256 } },
        // Each test runs in isolation (a fresh EVM per call), which changes nonces and gas. CI runs it so fixtures can
        // never again depend on the deployer's nonce (they deploy through ProxyDeployer, CREATE2). "isolate" is reserved.
        isolated: { fuzz: { runs: 256 }, isolate: true },
      },
    },
  },
});
