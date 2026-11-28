// Minimal driver for the diff-speed entry. RULES.txt: an entry writes main.ts, the program
// the harness runs; it reads every case from /input/cases.json, answers each one with run,
// and writes /output/answers.json. The grader runs `node /bot/main.ts` (Node 22.23.4, 1 CPU,
// 1024 MB, 10 s wall budget); solve.js is not tested on its own. A static import keeps the
// module graph flat and drops the house driver's dynamic import(); solve.js does no work at
// import time (the WASM compiles lazily on the first run), so setFlagsFromString
// ('--no-incremental-marking') still lands before any of the heavy work, as the rules
// explicitly allow an entry to tune V8's flags. Outside a container MAKEFUN_INPUT_DIR and
// MAKEFUN_OUTPUT_DIR stand in for /input and /output.

import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { setFlagsFromString } from 'node:v8';
import { run } from './solve.js';

setFlagsFromString('--no-incremental-marking');

const INPUT_DIR = process.env.MAKEFUN_INPUT_DIR ?? '/input';
const OUTPUT_DIR = process.env.MAKEFUN_OUTPUT_DIR ?? '/output';

const cases = JSON.parse(readFileSync(join(INPUT_DIR, 'cases.json'), 'utf8')) as { id: string; input: unknown }[];
const answers: unknown[] = [];
for (const c of cases) answers.push(run(c.input));
writeFileSync(join(OUTPUT_DIR, 'answers.json'), JSON.stringify(answers));
