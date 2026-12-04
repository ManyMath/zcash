//! Completes the witness of an old note from the roots of the subtrees after
//! its own.
//!
//! A lightwalletd server reports the root of every complete subtree of
//! 2^16 leaves of a note commitment tree. A witness that was advanced to the
//! end of its note's subtree has every sibling below that height. The
//! siblings above it are combinations of the later subtrees' roots, so the
//! blocks after the note's subtree need not be read.
//!
//! Nothing here trusts the reported roots: they are accepted only if, with
//! the frontier of the tree at the anchor, they hash to that tree's root.

use incrementalmerkletree::{
    frontier::{CommitmentTree, PathFiller},
    witness::IncrementalWitness,
    Hashable, Level,
};

/// The height of the subtrees a lightwalletd server reports roots for.
pub(crate) const SHARD_HEIGHT: u8 = 16;

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum CompletionError {
    /// Fewer roots than the tree at the anchor has complete subtrees.
    MissingRoots { have: usize, need: usize },
    /// The roots do not hash to the root of the tree at the anchor.
    RootMismatch,
    /// The witness was not advanced to the end of its note's subtree.
    ShardIncomplete,
    /// The witness is of a note the tree at the anchor does not hold, or of
    /// a note in the last, incomplete subtree, which no root stands for.
    NotCompletable,
}

/// The subtrees of a tree as of an anchor: the roots of the complete ones,
/// and the root of the last one when it has leaves and is not complete.
pub(crate) struct Shards<H> {
    height: u8,
    complete: Vec<H>,
    partial: Option<H>,
    leaves: u64,
}

impl<H: Hashable + Clone + PartialEq> Shards<H> {
    /// Takes the first roots of `roots`, as many as `anchor` has complete
    /// subtrees of `height`, and checks them against the root of `anchor`.
    pub(crate) fn at_anchor<const DEPTH: u8>(
        anchor: &CommitmentTree<H, DEPTH>,
        roots: &[H],
        height: u8,
    ) -> Result<Self, CompletionError> {
        assert!(height > 0 && height < DEPTH);
        let leaves = anchor.size() as u64;
        let need = (leaves >> height) as usize;
        if roots.len() < need {
            return Err(CompletionError::MissingRoots {
                have: roots.len(),
                need,
            });
        }
        // The frontier's lowest parents and its leaves are the last subtree.
        let partial = if leaves.is_multiple_of(1u64 << height) {
            None
        } else {
            let lowest = CommitmentTree::<H, DEPTH>::from_parts(
                anchor.left().clone(),
                anchor.right().clone(),
                anchor
                    .parents()
                    .iter()
                    .take(usize::from(height) - 1)
                    .cloned()
                    .collect(),
            )
            .map_err(|_| CompletionError::RootMismatch)?;
            Some(lowest.root_at_depth(height, PathFiller::empty()))
        };
        let shards = Shards {
            height,
            complete: roots[..need].to_vec(),
            partial,
            leaves,
        };
        if shards.root(DEPTH, 0) != anchor.root() {
            return Err(CompletionError::RootMismatch);
        }
        Ok(shards)
    }

    /// The root of the node `index` of `level`, which is at or above the
    /// height of the subtrees.
    fn root(&self, level: u8, index: u64) -> H {
        let first = index << (level - self.height);
        let complete = self.complete.len() as u64;
        if first > complete || (first == complete && self.partial.is_none()) {
            return H::empty_root(Level::from(level));
        }
        if level == self.height {
            return if first < complete {
                self.complete[first as usize].clone()
            } else {
                self.partial.clone().expect("checked above")
            };
        }
        H::combine(
            Level::from(level - 1),
            &self.root(level - 1, index * 2),
            &self.root(level - 1, index * 2 + 1),
        )
    }

    /// The witness of the same note as of the anchor. `witness` has to have
    /// been advanced to the end of its note's subtree, or further.
    ///
    /// The result is for proving only: it cannot be advanced again.
    pub(crate) fn complete<const DEPTH: u8>(
        &self,
        witness: &IncrementalWitness<H, DEPTH>,
    ) -> Result<IncrementalWitness<H, DEPTH>, CompletionError> {
        let tree = witness.tree();
        let position = u64::from(witness.witnessed_position());
        if position >= self.leaves || position >> self.height >= self.complete.len() as u64 {
            return Err(CompletionError::NotCompletable);
        }
        // A witness fills one sibling for each level its note's ancestor is
        // a left child at, lowest first.
        let is_left_child_at = |level: u8| match level {
            0 => tree.right().is_none(),
            level => tree
                .parents()
                .get(usize::from(level) - 1)
                .is_none_or(|parent| parent.is_none()),
        };
        let below = (0..self.height)
            .filter(|level| is_left_child_at(*level))
            .count();
        if witness.filled().len() < below {
            return Err(CompletionError::ShardIncomplete);
        }
        let mut filled = witness.filled()[..below].to_vec();
        for level in self.height..DEPTH {
            if is_left_child_at(level) {
                filled.push(self.root(level, (position >> level) + 1));
            }
        }
        let completed = IncrementalWitness::from_parts(tree.clone(), filled, None)
            .ok_or(CompletionError::NotCompletable)?;
        if completed.root() != self.root(DEPTH, 0) {
            return Err(CompletionError::RootMismatch);
        }
        Ok(completed)
    }
}

#[cfg(all(test, feature = "sapling-spend-build"))]
mod tests {
    use super::*;
    use sapling::Node;

    const DEPTH: u8 = sapling::NOTE_COMMITMENT_TREE_DEPTH;
    type Tree = CommitmentTree<Node, DEPTH>;
    type Witness = IncrementalWitness<Node, DEPTH>;

    fn leaf(i: u64) -> Node {
        let mut bytes = [0u8; 32];
        bytes[..8].copy_from_slice(&(i + 1).to_le_bytes());
        Option::from(Node::from_bytes(bytes)).expect("a small scalar")
    }

    /// The tree of `leaves` leaves, the roots of its complete subtrees of
    /// `height`, and for each of `positions` the witness advanced over the
    /// first `advance_to` leaves and the one advanced over all of them.
    fn fixture(
        leaves: u64,
        height: u8,
        positions: &[u64],
        advance_to: impl Fn(u64) -> u64,
    ) -> (Tree, Vec<Node>, Vec<(Witness, Witness)>) {
        let mut tree = Tree::empty();
        let mut roots = Vec::new();
        let mut shard = Tree::empty();
        let mut partial: Vec<Option<Witness>> = vec![None; positions.len()];
        let mut full: Vec<Option<Witness>> = vec![None; positions.len()];
        for i in 0..leaves {
            let node = leaf(i);
            for (at, position) in positions.iter().enumerate() {
                if i > *position {
                    if i < advance_to(*position) {
                        partial[at].as_mut().unwrap().append(node).unwrap();
                    }
                    full[at].as_mut().unwrap().append(node).unwrap();
                }
            }
            tree.append(node).unwrap();
            shard.append(node).unwrap();
            if (i + 1) % (1 << height) == 0 {
                roots.push(shard.root_at_depth(height, PathFiller::empty()));
                shard = Tree::empty();
            }
            for (at, position) in positions.iter().enumerate() {
                if i == *position {
                    partial[at] = Witness::from_tree(tree.clone());
                    full[at] = Witness::from_tree(tree.clone());
                }
            }
        }
        let witnesses = partial
            .into_iter()
            .zip(full)
            .map(|(a, b)| (a.unwrap(), b.unwrap()))
            .collect();
        (tree, roots, witnesses)
    }

    #[test]
    fn a_completed_witness_is_the_one_advanced_over_every_leaf() {
        const HEIGHT: u8 = 3;
        let end_of_shard = |position: u64| ((position >> HEIGHT) + 1) << HEIGHT;
        // Trees that end inside a subtree, on its last leaf, and on the
        // first leaf of one.
        for leaves in [17, 24, 25, 43, 64, 100] {
            let positions: Vec<u64> = (0..((leaves >> HEIGHT) << HEIGHT)).collect();
            let (tree, roots, witnesses) = fixture(leaves, HEIGHT, &positions, end_of_shard);
            let shards = Shards::at_anchor(&tree, &roots, HEIGHT).expect("roots match");
            for (partial, full) in &witnesses {
                let completed = shards.complete(partial).expect("completes");
                assert_eq!(completed.root(), tree.root(), "of {leaves}");
                assert_eq!(completed.path(), full.path(), "of {leaves}");
                // A witness that was advanced further, into later subtrees.
                assert_eq!(shards.complete(full).unwrap().path(), full.path());
            }
        }
    }

    #[test]
    fn roots_that_are_not_the_trees_are_refused() {
        const HEIGHT: u8 = 3;
        let end_of_shard = |position: u64| ((position >> HEIGHT) + 1) << HEIGHT;
        let (tree, roots, witnesses) = fixture(43, HEIGHT, &[5, 12, 41], end_of_shard);
        assert_eq!(roots.len(), 5);

        let mut wrong = roots.clone();
        wrong[3] = leaf(999);
        assert!(matches!(
            Shards::at_anchor(&tree, &wrong, HEIGHT),
            Err(CompletionError::RootMismatch)
        ));
        assert!(matches!(
            Shards::at_anchor(&tree, &roots[..4], HEIGHT),
            Err(CompletionError::MissingRoots { have: 4, need: 5 })
        ));
        // Roots of subtrees that were completed after the anchor are left out.
        let mut later = roots.clone();
        later.push(leaf(7));
        let shards = Shards::at_anchor(&tree, &later, HEIGHT).expect("roots match");

        // A note in the last, incomplete subtree has no root to stand on.
        assert_eq!(
            shards.complete(&witnesses[2].0).err(),
            Some(CompletionError::NotCompletable)
        );
        // A witness that stops before the end of its subtree.
        let (_, _, short) = fixture(43, HEIGHT, &[5, 12], |position| position + 2);
        assert_eq!(
            shards.complete(&short[0].0).err(),
            Some(CompletionError::ShardIncomplete)
        );
        // A witness of another tree.
        let (_, _, other) = fixture(20, HEIGHT, &[3], end_of_shard);
        let mut foreign = Tree::empty();
        for i in 0..8 {
            foreign.append(leaf(100 + i)).unwrap();
        }
        let mut foreign = Witness::from_tree(foreign).unwrap();
        for i in 0..8 {
            foreign.append(leaf(200 + i)).unwrap();
        }
        assert_eq!(
            shards.complete(&foreign).err(),
            Some(CompletionError::RootMismatch)
        );
        assert!(shards.complete(&other[0].0).is_ok());
    }

    #[test]
    fn an_empty_tree_has_no_subtrees() {
        let shards = Shards::at_anchor(&Tree::empty(), &[], SHARD_HEIGHT).expect("empty");
        assert!(shards.complete.is_empty());
        assert!(shards.partial.is_none());
    }
}
