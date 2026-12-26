//! One loaded model: its tokenizer and its ONNX session.

use crate::wire::{Code, Found, Spec, Window};
use ort::environment::Environment;
use ort::session::Session;
use ort::value::Tensor;
use std::path::Path;
use std::sync::Arc;
use tokenizers::{Encoding, Tokenizer, TruncationParams};

pub type Runtime = Arc<Environment>;

/// Loads the ONNX Runtime library, once per process.
pub fn runtime(library: &Path) -> Option<Runtime> {
    ort::init_from(library).ok()?.build().ok().map(Arc::new)
}

pub struct Model {
    session: Session,
    tokenizer: Tokenizer,
}

impl Model {
    pub fn load(runtime: &Runtime, spec: &Spec, threads: usize) -> Result<Model, Code> {
        if !spec.onnx.is_file() || !spec.tokenizer.is_file() {
            return Err(Code::ModelMissing);
        }
        let tokenizer = tokenizer(spec).ok_or(Code::ModelInvalid)?;
        let session = session(runtime, &spec.onnx, threads).map_err(|_| Code::ModelInvalid)?;
        let known = |name: &str| matches!(name, "input_ids" | "attention_mask");
        if session.outputs().is_empty() || !session.inputs().iter().all(|input| known(input.name()))
        {
            return Err(Code::ModelInvalid);
        }
        Ok(Model { session, tokenizer })
    }

    /// Cuts `text` into the windows to run, in order. Text without tokens has
    /// none.
    pub fn windows(&self, text: &str) -> Result<Vec<Encoding>, Code> {
        let mut first = self
            .tokenizer
            .encode_char_offsets(text, true)
            .map_err(|_| Code::RunFailed)?;
        let rest = first.take_overflowing();
        let windows = std::iter::once(first).chain(rest);
        Ok(windows.filter(|window| !window.is_empty()).collect())
    }

    pub fn run(&mut self, id: u64, window: &Encoding) -> Result<Window, Code> {
        let covered = || window.get_offsets().iter().filter(|(a, b)| a < b);
        Ok(Window {
            id,
            start: covered().map(|(a, _)| *a).min().unwrap_or(0),
            end: covered().map(|(_, b)| *b).max().unwrap_or(0),
            found: self.infer(window).map_err(|_| Code::RunFailed)?,
        })
    }

    fn infer(&mut self, window: &Encoding) -> ort::Result<Found> {
        let count = window.len();
        let ids: Vec<i64> = window.get_ids().iter().map(|id| i64::from(*id)).collect();
        let mut inputs = ort::inputs!["input_ids" => Tensor::from_array(([1, count], ids))?];
        if self
            .session
            .inputs()
            .iter()
            .any(|input| input.name() == "attention_mask")
        {
            let mask = Tensor::from_array(([1, count], vec![1i64; count]))?;
            inputs.push(("attention_mask".into(), mask.into()));
        }
        let outputs = self.session.run(inputs)?;
        let (shape, values) = outputs[0].try_extract_tensor::<f32>()?;
        match **shape {
            [1, tokens, labels] if tokens == count as i64 && labels > 0 => Ok(Found::Tokens(
                tokens_found(values.chunks_exact(labels as usize), window.get_offsets()),
            )),
            [1, labels] if labels > 0 => Ok(Found::Scores(values.to_vec())),
            _ => Err(ort::Error::new("unexpected output shape")),
        }
    }
}

fn tokenizer(spec: &Spec) -> Option<Tokenizer> {
    let mut tokenizer = Tokenizer::from_file(&spec.tokenizer).ok()?;
    let added = tokenizer.get_post_processor().map_or(0, |post| {
        tokenizers::PostProcessor::added_tokens(post, false)
    });
    // Each window must move forward past the tokens it repeats.
    if spec.window <= added || spec.overlap >= spec.window - added {
        return None;
    }
    tokenizer.with_padding(None);
    tokenizer
        .with_truncation(Some(TruncationParams {
            max_length: spec.window,
            stride: spec.overlap,
            ..Default::default()
        }))
        .ok()?;
    Some(tokenizer)
}

fn session(runtime: &Runtime, onnx: &Path, threads: usize) -> ort::Result<Session> {
    Session::builder(runtime)?
        .with_intra_threads(threads)?
        .commit_from_file(onnx)
}

/// The highest-scoring label of each token that covers text, without label 0.
fn tokens_found<'a>(
    rows: impl Iterator<Item = &'a [f32]>,
    offsets: &[(usize, usize)],
) -> Vec<(usize, usize, usize, usize)> {
    rows.zip(offsets)
        .filter(|(_, (start, end))| start < end)
        .enumerate()
        .map(|(index, (row, (start, end)))| (index, *start, *end, highest(row)))
        .filter(|(.., label)| *label != 0)
        .collect()
}

/// The index of the largest value. The first wins a tie.
fn highest(row: &[f32]) -> usize {
    let mut best = 0;
    for (label, value) in row.iter().enumerate() {
        if *value > row[best] {
            best = label;
        }
    }
    best
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn label_zero_leaves_a_gap_and_added_tokens_do_not() {
        let (no, yes) = ([1.0, 0.0], [0.0, 1.0]);
        let rows = [no, yes, no, yes, no];
        let offsets = [(0, 0), (0, 3), (3, 5), (5, 9), (0, 0)];
        assert_eq!(
            tokens_found(rows.iter().map(|row| row.as_slice()), &offsets),
            [(0, 0, 3, 1), (2, 5, 9, 1)]
        );
    }

    #[test]
    fn the_first_label_wins_a_tie() {
        assert_eq!(highest(&[0.5, 2.0, 2.0]), 1);
    }
}
