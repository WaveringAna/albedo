//! Loaded models, each on a thread of its own, so a request never waits for
//! another model. Requests for one model take turns window by window, so a
//! short text does not wait for a long one to finish.

use crate::model::{Model, Runtime};
use crate::wire::{Code, Event, Job, Output, Spec};
use std::collections::{HashMap, HashSet, VecDeque};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;
use tokenizers::Encoding;

pub struct Pool(Arc<Shared>);

struct Shared {
    runtime: Runtime,
    output: Arc<Output>,
    threads: usize,
    idle: Duration,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    workers: HashMap<Spec, Sender<Job>>,
    running: HashSet<u64>,
    cancelled: HashSet<u64>,
}

impl Pool {
    pub fn new(runtime: Runtime, output: Arc<Output>, threads: usize, idle: Duration) -> Pool {
        Pool(Arc::new(Shared {
            runtime,
            output,
            threads,
            idle,
            state: Mutex::default(),
        }))
    }

    pub fn submit(&self, job: Job) {
        let mut state = self.0.state();
        if !state.running.insert(job.id) {
            drop(state);
            return self.0.output.send(&Event::Error {
                id: job.id,
                code: Code::InvalidRequest,
            });
        }
        let worker = state.workers.entry(job.model.clone()).or_insert_with(|| {
            let (sender, jobs) = channel();
            let (shared, spec) = (self.0.clone(), job.model.clone());
            std::thread::spawn(move || Worker::new(shared, spec, jobs).work());
            sender
        });
        // A worker leaves the map before it stops, under the same lock.
        worker.send(job).expect("a listed worker is running");
    }

    /// Stops a request before its next window. An id that is not running is
    /// ignored, because its last event may already be on the way.
    pub fn cancel(&self, id: u64) {
        let mut state = self.0.state();
        if state.running.contains(&id) {
            state.cancelled.insert(id);
        }
    }
}

impl Shared {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap()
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

struct Worker {
    shared: Arc<Shared>,
    spec: Spec,
    jobs: Receiver<Job>,
    model: Option<Model>,
    active: VecDeque<Active>,
}

impl Worker {
    fn new(shared: Arc<Shared>, spec: Spec, jobs: Receiver<Job>) -> Worker {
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
                                drop(state);
                                drop(self);
                                return release_memory();
                            }
                        }
                    }
                    Err(RecvTimeoutError::Disconnected) => return,
                }
            }
            while let Ok(job) = self.jobs.try_recv() {
                self.start(job);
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

/// Returns freed memory to the system. A tokenizer is many small allocations,
/// which glibc otherwise keeps for reuse.
fn release_memory() {
    #[cfg(all(target_os = "linux", target_env = "gnu"))]
    // SAFETY: `malloc_trim` is safe to call from any thread.
    unsafe {
        libc::malloc_trim(0);
    }
}
