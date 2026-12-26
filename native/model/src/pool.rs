//! Loaded models, each on a thread of its own, so a request never waits for
//! another model. Requests for one model take turns window by window, so a
//! short text does not wait for a long one to finish.

use crate::model::Model;
use crate::wire::{Code, Event, Input, Job, Output, Spec};
use ort::environment::Environment;
use std::collections::{HashMap, HashSet, VecDeque};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::sync::{Mutex, MutexGuard};
use std::thread::Scope;
use std::time::Duration;
use tokenizers::Encoding;

/// What every model thread uses.
pub struct Shared {
    runtime: Environment,
    output: Output,
    inputs: Sender<Input>,
    threads: usize,
    idle: Duration,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    workers: HashMap<Spec, Sender<Job>>,
    running: HashSet<u64>,
    cancelled: HashSet<u64>,
    stopping: bool,
}

/// Starts model threads in a scope. Dropping it tells them all to stop, and the
/// scope waits until they have.
pub struct Pool<'scope, 'env> {
    scope: &'scope Scope<'scope, 'env>,
    shared: &'scope Shared,
}

impl<'scope, 'env> Pool<'scope, 'env> {
    pub fn new(scope: &'scope Scope<'scope, 'env>, shared: &'scope Shared) -> Self {
        Pool { scope, shared }
    }

    pub fn send(&self, event: &Event) {
        self.shared.output.send(event);
    }

    /// Whether no model is loaded or loading.
    pub fn is_empty(&self) -> bool {
        self.shared.state().workers.is_empty()
    }

    pub fn submit(&self, job: Job) {
        let mut state = self.shared.state();
        if !state.running.insert(job.id) {
            drop(state);
            return self.send(&Event::Error {
                id: job.id,
                code: Code::InvalidRequest,
            });
        }
        let worker = state.workers.entry(job.model.clone()).or_insert_with(|| {
            let (sender, jobs) = channel();
            let worker = Worker::new(self.shared, job.model.clone(), jobs);
            self.scope.spawn(move || worker.work());
            sender
        });
        // A worker leaves the map before it stops, under the same lock.
        worker.send(job).expect("a listed worker is running");
    }

    /// Stops a request before its next window. An id that is not running is
    /// ignored, because its last event may already be on the way.
    pub fn cancel(&self, id: u64) {
        let mut state = self.shared.state();
        if state.running.contains(&id) {
            state.cancelled.insert(id);
        }
    }
}

impl Drop for Pool<'_, '_> {
    fn drop(&mut self) {
        let mut state = self.shared.state();
        state.stopping = true;
        // An idle worker wakes when its sender goes.
        state.workers.clear();
    }
}

impl Shared {
    pub fn new(
        runtime: Environment,
        output: Output,
        inputs: Sender<Input>,
        threads: usize,
        idle: Duration,
    ) -> Shared {
        Shared {
            runtime,
            output,
            inputs,
            threads,
            idle,
            state: Mutex::default(),
        }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap()
    }

    fn stopping(&self) -> bool {
        self.state().stopping
    }

    fn cancelled(&self, id: u64) -> bool {
        self.state().cancelled.contains(&id)
    }

    /// Sends a request's last event. The id is free again first, so the reader
    /// can reuse it as soon as it sees the event.
    fn finish(&self, id: u64, event: Event) {
        let mut state = self.state();
        state.running.remove(&id);
        state.cancelled.remove(&id);
        drop(state);
        self.output.send(&event);
    }
}

struct Active {
    id: u64,
    windows: std::vec::IntoIter<Encoding>,
}

struct Worker<'a> {
    shared: &'a Shared,
    spec: Spec,
    jobs: Receiver<Job>,
    model: Option<Model>,
    active: VecDeque<Active>,
}

impl<'a> Worker<'a> {
    fn new(shared: &'a Shared, spec: Spec, jobs: Receiver<Job>) -> Worker<'a> {
        Worker {
            shared,
            spec,
            jobs,
            model: None,
            active: VecDeque::new(),
        }
    }

    fn work(mut self) {
        loop {
            if self.active.is_empty() {
                match self.jobs.recv_timeout(self.shared.idle) {
                    Ok(job) => self.start(job),
                    Err(RecvTimeoutError::Timeout) => {
                        let mut state = self.shared.state();
                        match self.jobs.try_recv() {
                            Ok(job) => {
                                drop(state);
                                self.start(job);
                            }
                            Err(_) => {
                                state.workers.remove(&self.spec);
                                if state.workers.is_empty() {
                                    // Fails only when already stopping.
                                    let _ = self.shared.inputs.send(Input::Idle);
                                }
                                return;
                            }
                        }
                    }
                    Err(RecvTimeoutError::Disconnected) => return,
                }
            }
            while !self.shared.stopping()
                && let Ok(job) = self.jobs.try_recv()
            {
                self.start(job);
            }
            if self.shared.stopping() {
                return;
            }
            self.step();
        }
    }

    /// Loads the model if needed and queues the job's windows.
    fn start(&mut self, job: Job) {
        let id = job.id;
        if self.shared.cancelled(id) {
            return self.shared.finish(id, Event::Cancelled { id });
        }
        match self.guarded(|model| model.windows(&job.text)) {
            Ok(windows) => self.active.push_back(Active {
                id,
                windows: windows.into_iter(),
            }),
            Err(code) => self.shared.finish(id, Event::Error { id, code }),
        }
    }

    /// Runs one window of the request whose turn it is.
    fn step(&mut self) {
        let Some(mut active) = self.active.pop_front() else {
            return;
        };
        let id = active.id;
        if self.shared.cancelled(id) {
            return self.shared.finish(id, Event::Cancelled { id });
        }
        let Some(window) = active.windows.next() else {
            return self.shared.finish(id, Event::Done { id });
        };
        match self.guarded(|model| model.run(id, &window)) {
            Ok(found) => {
                self.shared.output.send(&Event::Window(found));
                if active.windows.len() == 0 {
                    self.shared.finish(id, Event::Done { id });
                } else {
                    self.active.push_back(active);
                }
            }
            Err(code) => self.shared.finish(id, Event::Error { id, code }),
        }
    }

    /// Calls `work` with the loaded model. A panic fails the request and drops
    /// the model, so the next request starts from a fresh one.
    fn guarded<T>(&mut self, work: impl FnOnce(&mut Model) -> Result<T, Code>) -> Result<T, Code> {
        let mut model = match self.model.take() {
            Some(model) => model,
            None => catch_unwind(AssertUnwindSafe(|| {
                Model::load(&self.shared.runtime, &self.spec, self.shared.threads)
            }))
            .unwrap_or(Err(Code::ModelInvalid))?,
        };
        let result = catch_unwind(AssertUnwindSafe(|| work(&mut model)));
        match result {
            Ok(result) => {
                self.model = Some(model);
                result
            }
            Err(_) => Err(Code::RunFailed),
        }
    }
}
