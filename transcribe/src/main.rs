//! Speech to text with Telegram's TinyASR (https://github.com/dkaraush/tinyasr).
//! Reads raw 32-bit float mono 16 kHz audio on stdin and prints the text, or nothing if there is no speech.
//! Usage: miko-transcribe MODELS_DIR LANG[,LANG...]
use std::io::Read;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().collect();
    let [_, dir, langs] = args.as_slice() else {
        return Err("usage: miko-transcribe MODELS_DIR LANG[,LANG...]".into());
    };

    let mut raw = Vec::new();
    std::io::stdin().read_to_end(&mut raw)?;
    let pcm: Vec<f32> = raw.as_chunks::<4>().0.iter().map(|b| f32::from_le_bytes(*b)).collect();

    let vad = format!("{dir}/silero_vad.onnx");
    let mut models = tinyasr::Models::load_file(format!("{dir}/en-es-it-pt.tzf"), &vad)?;
    models.set_threads(2);
    let mut detector = tinyasr::lid::Model::from_file(format!("{dir}/tinylid.bin"))?;
    detector.set_vad(&std::fs::read(&vad)?)?;

    let candidates: Vec<&str> = langs.split(',').collect();
    let Some((lang, _)) = detector.detect(&pcm, &candidates) else { return Ok(()) };

    let mut transcription = tinyasr::Transcription::new(&models, &lang, 0)?;
    transcription.push(&pcm);
    transcription.finish();
    let words: Vec<String> = transcription.flatten().map(|word| word.text).collect();
    println!("{}", words.join(" "));
    Ok(())
}
