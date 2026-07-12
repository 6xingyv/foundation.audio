use rand::seq::SliceRandom;
use types::{PlayMode, QueueItem};

/// Playback queue with deterministic peek/advance semantics.
///
/// In shuffle mode `peek_next` may prepare the next shuffle cycle, but it never
/// changes the selected item. A following `next` is therefore guaranteed to
/// return the item that was peeked.
#[derive(Debug)]
pub struct Queue {
    items: Vec<QueueItem>,
    current_index: Option<usize>,
    shuffle_order: Vec<usize>,
    shuffle_cursor: usize,
}

impl Queue {
    pub fn new() -> Self {
        Self {
            items: Vec::new(),
            current_index: None,
            shuffle_order: Vec::new(),
            shuffle_cursor: 0,
        }
    }

    pub fn add(&mut self, item: QueueItem) {
        self.items.push(item);
        self.invalidate_shuffle();
    }

    pub fn add_path(&mut self, path: String) {
        self.add(QueueItem::Path(path));
    }

    pub fn add_fd(&mut self, fd: i32) {
        self.add(QueueItem::Fd(fd));
    }

    /// Removes every item and returns them so resource-owning callers can
    /// release raw descriptors at their API boundary.
    pub fn drain(&mut self) -> Vec<QueueItem> {
        self.current_index = None;
        self.invalidate_shuffle();
        std::mem::take(&mut self.items)
    }

    pub fn len(&self) -> usize {
        self.items.len()
    }

    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    pub fn current_index(&self) -> Option<usize> {
        self.current_index
    }

    pub fn current(&self) -> Option<&QueueItem> {
        self.current_index.and_then(|index| self.items.get(index))
    }

    pub fn get(&self, index: usize) -> Option<&QueueItem> {
        self.items.get(index)
    }

    pub fn set_current_index(&mut self, index: usize) -> bool {
        if index >= self.items.len() {
            return false;
        }
        self.current_index = Some(index);
        self.invalidate_shuffle();
        true
    }

    pub fn restore_current_index(&mut self, index: Option<usize>) {
        self.current_index = index.filter(|&value| value < self.items.len());
        self.invalidate_shuffle();
    }

    pub fn next(&mut self, mode: PlayMode) -> Option<QueueItem> {
        let target = self.next_index(mode)?;
        self.commit_index(target, mode);
        self.items.get(target).cloned()
    }

    pub fn previous(&mut self, mode: PlayMode) -> Option<QueueItem> {
        if self.items.is_empty() {
            return None;
        }

        let target = match self.current_index {
            None => 0,
            Some(index) => match mode {
                PlayMode::SingleLoop => index,
                PlayMode::Shuffle => {
                    self.ensure_shuffle(index);
                    if self.shuffle_cursor == 0 {
                        *self.shuffle_order.last()?
                    } else {
                        self.shuffle_order[self.shuffle_cursor - 1]
                    }
                }
                PlayMode::ListLoop => {
                    if index == 0 {
                        self.items.len() - 1
                    } else {
                        index - 1
                    }
                }
                PlayMode::None => index.checked_sub(1)?,
            },
        };

        self.commit_index(target, mode);
        self.items.get(target).cloned()
    }

    /// Returns the next track without changing the selected queue index.
    pub fn peek_next(&mut self, mode: PlayMode) -> Option<QueueItem> {
        let target = self.next_index(mode)?;
        self.items.get(target).cloned()
    }

    fn next_index(&mut self, mode: PlayMode) -> Option<usize> {
        if self.items.is_empty() {
            return None;
        }

        let Some(index) = self.current_index else {
            return Some(if mode == PlayMode::Shuffle {
                self.prepare_initial_shuffle();
                self.shuffle_order[0]
            } else {
                0
            });
        };

        match mode {
            PlayMode::SingleLoop => Some(index),
            PlayMode::Shuffle => {
                self.ensure_shuffle(index);
                if self.items.len() == 1 {
                    return Some(index);
                }
                if self.shuffle_cursor + 1 >= self.shuffle_order.len() {
                    self.prepare_next_shuffle_cycle(index);
                }
                self.shuffle_order.get(self.shuffle_cursor + 1).copied()
            }
            PlayMode::ListLoop => Some((index + 1) % self.items.len()),
            PlayMode::None => self.items.get(index + 1).map(|_| index + 1),
        }
    }

    fn commit_index(&mut self, index: usize, mode: PlayMode) {
        self.current_index = Some(index);
        if mode == PlayMode::Shuffle {
            if let Some(position) = self.shuffle_order.iter().position(|&value| value == index) {
                self.shuffle_cursor = position;
            }
        } else {
            self.invalidate_shuffle();
        }
    }

    fn ensure_shuffle(&mut self, current: usize) {
        let valid = self.shuffle_order.len() == self.items.len()
            && self.shuffle_order.get(self.shuffle_cursor) == Some(&current);
        if !valid {
            self.shuffle_order = (0..self.items.len()).filter(|&i| i != current).collect();
            self.shuffle_order.shuffle(&mut rand::rng());
            self.shuffle_order.insert(0, current);
            self.shuffle_cursor = 0;
        }
    }

    fn prepare_initial_shuffle(&mut self) {
        self.shuffle_order = (0..self.items.len()).collect();
        self.shuffle_order.shuffle(&mut rand::rng());
        self.shuffle_cursor = 0;
    }

    fn prepare_next_shuffle_cycle(&mut self, current: usize) {
        let mut remaining: Vec<_> = (0..self.items.len()).filter(|&i| i != current).collect();
        remaining.shuffle(&mut rand::rng());
        self.shuffle_order.clear();
        self.shuffle_order.push(current);
        self.shuffle_order.extend(remaining);
        self.shuffle_cursor = 0;
    }

    fn invalidate_shuffle(&mut self) {
        self.shuffle_order.clear();
        self.shuffle_cursor = 0;
    }
}

impl Default for Queue {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn queue(size: usize) -> Queue {
        let mut queue = Queue::new();
        for index in 0..size {
            queue.add_path(index.to_string());
        }
        queue
    }

    fn path(item: QueueItem) -> String {
        match item {
            QueueItem::Path(path) => path,
            QueueItem::Fd(_) => panic!("expected a path"),
        }
    }

    #[test]
    fn none_mode_stops_at_both_ends() {
        let mut queue = queue(2);
        assert!(queue.set_current_index(0));
        assert!(queue.previous(PlayMode::None).is_none());
        assert_eq!(queue.current_index(), Some(0));
        assert_eq!(path(queue.next(PlayMode::None).unwrap()), "1");
        assert!(queue.next(PlayMode::None).is_none());
        assert_eq!(queue.current_index(), Some(1));
    }

    #[test]
    fn list_loop_wraps() {
        let mut queue = queue(2);
        queue.set_current_index(1);
        assert_eq!(path(queue.next(PlayMode::ListLoop).unwrap()), "0");
        assert_eq!(path(queue.previous(PlayMode::ListLoop).unwrap()), "1");
    }

    #[test]
    fn single_loop_reopens_the_current_item_in_both_directions() {
        let mut queue = queue(3);
        queue.set_current_index(1);

        assert_eq!(path(queue.peek_next(PlayMode::SingleLoop).unwrap()), "1");
        assert_eq!(path(queue.next(PlayMode::SingleLoop).unwrap()), "1");
        assert_eq!(path(queue.previous(PlayMode::SingleLoop).unwrap()), "1");
        assert_eq!(queue.current_index(), Some(1));
    }

    #[test]
    fn shuffle_peek_matches_advance_across_many_cycles() {
        let mut queue = queue(5);
        queue.set_current_index(0);
        for _ in 0..30 {
            let peeked = path(queue.peek_next(PlayMode::Shuffle).unwrap());
            let advanced = path(queue.next(PlayMode::Shuffle).unwrap());
            assert_eq!(peeked, advanced);
        }
    }

    #[test]
    fn shuffle_does_not_repeat_at_cycle_boundary() {
        let mut queue = queue(4);
        queue.set_current_index(0);
        for _ in 0..20 {
            let before = queue.current_index().unwrap();
            queue.next(PlayMode::Shuffle).unwrap();
            assert_ne!(queue.current_index().unwrap(), before);
        }
    }

    #[test]
    fn invalid_selection_preserves_current_item() {
        let mut queue = queue(2);
        queue.set_current_index(1);
        assert!(!queue.set_current_index(9));
        assert_eq!(queue.current_index(), Some(1));
    }
}
