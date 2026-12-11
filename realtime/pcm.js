// Integer phase keeps the stream's sample count independent of packet boundaries.
// Average the portions of each PCM16 sample that overlap an output sample.
export function createPcmResampler(inputRate, outputRate) {
  let occupiedTicks = 0;
  let weightedSum = 0;

  return {
    convert(input) {
      if (input.length % 2 !== 0) throw new RangeError("incomplete_pcm_sample");
      const sampleCount = input.length / 2;
      const output = Buffer.alloc(Math.floor((occupiedTicks + sampleCount * outputRate) / inputRate) * 2);
      let written = 0;

      for (let offset = 0; offset < input.length; offset += 2) {
        const sample = input.readInt16LE(offset);
        let remaining = outputRate;
        while (remaining > 0) {
          const overlap = Math.min(remaining, inputRate - occupiedTicks);
          weightedSum += sample * overlap;
          occupiedTicks += overlap;
          remaining -= overlap;
          if (occupiedTicks === inputRate) {
            output.writeInt16LE(Math.round(weightedSum / inputRate), written);
            written += 2;
            occupiedTicks = 0;
            weightedSum = 0;
          }
        }
      }

      return output;
    },
    reset() {
      occupiedTicks = 0;
      weightedSum = 0;
    },
  };
}
