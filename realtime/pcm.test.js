import assert from "node:assert/strict";
import { test } from "node:test";
import { createPcmResampler } from "./pcm.js";

test("streaming resampling keeps duration and values across uneven frame boundaries", () => {
  for (const [inputRate, outputRate] of [[44_100, 16_000], [24_000, 44_100]]) {
    const audio = Buffer.alloc(inputRate * 2);
    for (let index = 0; index < inputRate; index++) {
      audio.writeInt16LE(Math.round(30_000 * Math.sin(index / 23)), index * 2);
    }
    const full = createPcmResampler(inputRate, outputRate).convert(audio);
    const stream = createPcmResampler(inputRate, outputRate);
    const split = [];
    for (let offset = 0; offset < audio.length; offset += 1538) {
      split.push(stream.convert(audio.subarray(offset, offset + 1538)));
    }
    assert.equal(full.length, outputRate * 2);
    assert.deepEqual(Buffer.concat(split), full);
  }
});
