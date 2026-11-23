// SPDX-License-Identifier: UNLICENSED
// `npm run smoke -- --network <name>`, with its settings in the environment: see `smokeCommand` in `scripts/lib/smoke.ts`.
import { network } from "hardhat";

import { smokeCommand } from "./lib/smoke.js";

process.exitCode = await smokeCommand(process.env, await network.create(), console.log);
