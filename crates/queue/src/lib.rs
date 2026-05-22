use types::{PlayMode, QueueItem};
use rand::seq::SliceRandom;

pub struct Queue {
    pub items: Vec<QueueItem>,
    pub current_index: Option<usize>,
    shuffle_order: Vec<usize>,
}

impl Queue {
    pub fn new() -> Self {
        Self { items: Vec::new(), current_index: None, shuffle_order: Vec::new() }
    }

    pub fn add(&mut self, item: QueueItem) { self.items.push(item); }
    pub fn add_path(&mut self, p: String) { self.items.push(QueueItem::Path(p)); }
    pub fn add_fd(&mut self, fd: i32) { self.items.push(QueueItem::Fd(fd)); }

    pub fn clear(&mut self) {
        self.items.clear();
        self.current_index = None;
        self.shuffle_order.clear();
    }

    pub fn len(&self) -> usize { self.items.len() }
    pub fn is_empty(&self) -> bool { self.items.is_empty() }

    pub fn current(&self) -> Option<&QueueItem> {
        self.current_index.and_then(|i| self.items.get(i))
    }

    pub fn set_current_index(&mut self, index: usize) {
        if index < self.items.len() {
            self.current_index = Some(index);
            self.shuffle_order.clear();
        }
    }

    pub fn next(&mut self, mode: PlayMode) -> Option<QueueItem> {
        if self.items.is_empty() { return None; }

        if let Some(idx) = self.current_index {
            return match mode {
                PlayMode::SingleLoop => Some(self.items[idx].clone()),
                PlayMode::Shuffle => {
                    self.ensure_shuffle(idx);
                    let pos = self.shuffle_order.iter().position(|&i| i == idx)?;
                    let next_pos = pos + 1;
                    if next_pos < self.shuffle_order.len() {
                        let next_idx = self.shuffle_order[next_pos];
                        self.current_index = Some(next_idx);
                        Some(self.items[next_idx].clone())
                    } else {
                        self.regenerate_shuffle_order(usize::MAX);
                        let next_idx = self.shuffle_order[0];
                        self.current_index = Some(next_idx);
                        Some(self.items[next_idx].clone())
                    }
                }
                PlayMode::ListLoop => {
                    let n = (idx + 1) % self.items.len();
                    self.current_index = Some(n);
                    Some(self.items[n].clone())
                }
                PlayMode::None => {
                    let n = idx + 1;
                    if n < self.items.len() {
                        self.current_index = Some(n);
                        Some(self.items[n].clone())
                    } else {
                        None
                    }
                }
            };
        }

        let first = if mode == PlayMode::Shuffle {
            self.regenerate_shuffle_order(usize::MAX);
            self.shuffle_order[0]
        } else { 0 };
        self.current_index = Some(first);
        Some(self.items[first].clone())
    }

    pub fn previous(&mut self, mode: PlayMode) -> Option<QueueItem> {
        if self.items.is_empty() { return None; }

        if let Some(idx) = self.current_index {
            return match mode {
                PlayMode::SingleLoop => Some(self.items[idx].clone()),
                PlayMode::Shuffle => {
                    self.ensure_shuffle(idx);
                    let pos = self.shuffle_order.iter().position(|&i| i == idx)?;
                    let prev_pos = if pos > 0 { pos - 1 } else { self.shuffle_order.len() - 1 };
                    let prev_idx = self.shuffle_order[prev_pos];
                    self.current_index = Some(prev_idx);
                    Some(self.items[prev_idx].clone())
                }
                PlayMode::ListLoop => {
                    let p = if idx == 0 { self.items.len() - 1 } else { idx - 1 };
                    self.current_index = Some(p);
                    Some(self.items[p].clone())
                }
                PlayMode::None => {
                    let p = if idx > 0 { idx - 1 } else { 0 };
                    self.current_index = Some(p);
                    Some(self.items[p].clone())
                }
            };
        }

        self.current_index = Some(0);
        Some(self.items[0].clone())
    }

    /// Peek at the next track without advancing. Mutable because shuffle may need to prime.
    pub fn peek_next(&mut self, mode: PlayMode) -> Option<QueueItem> {
        if self.items.is_empty() { return None; }

        if let Some(idx) = self.current_index {
            return match mode {
                PlayMode::SingleLoop => Some(self.items[idx].clone()),
                PlayMode::Shuffle => {
                    self.ensure_shuffle(idx);
                    let pos = self.shuffle_order.iter().position(|&i| i == idx)?;
                    let next_pos = pos + 1;
                    let target = if next_pos < self.shuffle_order.len() {
                        self.shuffle_order[next_pos]
                    } else {
                        self.shuffle_order[0]
                    };
                    Some(self.items[target].clone())
                }
                PlayMode::ListLoop => {
                    let n = (idx + 1) % self.items.len();
                    Some(self.items[n].clone())
                }
                PlayMode::None => {
                    let n = idx + 1;
                    if n < self.items.len() { Some(self.items[n].clone()) } else { None }
                }
            };
        }

        Some(self.items[0].clone())
    }

    fn ensure_shuffle(&mut self, idx: usize) {
        if self.shuffle_order.is_empty() || self.shuffle_order.len() != self.items.len() {
            self.regenerate_shuffle_order(idx);
        }
    }

    fn regenerate_shuffle_order(&mut self, current_idx: usize) {
        let mut rng = rand::rng();
        self.shuffle_order.clear();
        for i in 0..self.items.len() {
            if i != current_idx { self.shuffle_order.push(i); }
        }
        self.shuffle_order.shuffle(&mut rng);
        if current_idx != usize::MAX && current_idx < self.items.len() {
            self.shuffle_order.insert(0, current_idx);
        }
    }
}

impl Default for Queue {
    fn default() -> Self { Self::new() }
}
