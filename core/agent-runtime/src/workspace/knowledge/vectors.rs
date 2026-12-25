//! Local sparse embeddings. Each feature is either a normalized term or a
//! bilingual concept. Vectors never leave the authorized in-memory collection.
use super::*;
use std::hash::{DefaultHasher, Hash, Hasher};

type Id = (String, String, i64, i64);
pub(super) struct Passage {
    start: i64,
    end: i64,
    embedding: Embedding,
}
pub(super) struct Embedding {
    values: Vec<(u64, f32)>,
    concepts: u64,
}

impl Embedding {
    pub(super) fn new(text: &str) -> Self {
        let mut frequencies = BTreeMap::<u64, u32>::new();
        for token in terms(text) {
            // Single Han characters are useful for strict search, but usually
            // too ambiguous to widen a passage's semantic scope on their own.
            if token.chars().count() < 2
                || matches!(
                    token.as_str(),
                    "the"
                        | "and"
                        | "for"
                        | "with"
                        | "how"
                        | "are"
                        | "this"
                        | "what"
                        | "please"
                        | "如何"
                        | "什么"
                        | "可以"
                )
            {
                continue;
            }
            let mut h = DefaultHasher::new();
            token.hash(&mut h);
            *frequencies.entry(h.finish()).or_default() += 1;
        }
        let mut values = frequencies
            .into_iter()
            .map(|(k, n)| (k, 1. + (n as f32).ln()))
            .collect::<Vec<_>>();
        let magnitude = values.iter().map(|(_, x)| x * x).sum::<f32>().sqrt();
        if magnitude > 0. {
            for (_, v) in &mut values {
                *v /= magnitude;
            }
        }
        Self {
            values,
            concepts: concepts::vector(&text.to_ascii_lowercase()),
        }
    }
    fn similarity(&self, other: &Self) -> f32 {
        let mut score = 0.;
        for &(k, w) in &self.values {
            if let Ok(i) = other.values.binary_search_by_key(&k, |v| v.0) {
                score += w * other.values[i].1;
            }
        }
        let overlap = (self.concepts & other.concepts).count_ones() as f32;
        let norm = ((self.concepts.count_ones() * other.concepts.count_ones()) as f32).sqrt();
        if norm == 0. {
            score
        } else {
            0.55 * score + 0.45 * overlap / norm
        }
    }
    pub(super) fn matches(&self, other: &Self) -> bool {
        self.similarity(other) >= 0.13
    }
}

pub(super) fn build(
    c: &KnowledgeCollection,
    stop: &AtomicBool,
    text: &str,
) -> Result<Vec<Passage>, KnowledgeError> {
    chunks(text)
        .map(|(lo, hi, body)| {
            check_live(c, stop)?;
            Ok(Passage {
                start: lo as i64,
                end: hi as i64,
                embedding: Embedding::new(body),
            })
        })
        .collect()
}

pub(super) fn merge(
    c: &KnowledgeCollection,
    stop: &AtomicBool,
    docs: &BTreeMap<String, Source>,
    path: Option<&str>,
    query: &Embedding,
    exact: Vec<Id>,
    limit: usize,
) -> Result<Vec<Id>, KnowledgeError> {
    let mut ranks = BTreeMap::new();
    for (rank, id) in exact.into_iter().enumerate() {
        ranks.insert(id, 1.0 / (30. + rank as f64));
    }
    let mut seen = BTreeSet::new();
    let mut semantic = Vec::new();
    for (name, source) in docs {
        if path.is_some_and(|p| p != name) || !seen.insert(&source.sha) {
            continue;
        }
        for entry in source.vectors.as_ref().ok_or(KnowledgeError::Stale)? {
            check_live(c, stop)?;
            let score = query.similarity(&entry.embedding);
            if score >= 0.13 {
                semantic.push((
                    score,
                    (name.clone(), source.sha.clone(), entry.start, entry.end),
                ))
            }
        }
    }
    semantic.sort_by(|a, b| b.0.total_cmp(&a.0).then(a.1.cmp(&b.1)));
    for (rank, (_, id)) in semantic.into_iter().take(limit + 1).enumerate() {
        *ranks.entry(id).or_default() += 1.0 / (40. + rank as f64);
    }
    let mut out = ranks.into_iter().collect::<Vec<_>>();
    out.sort_by(|a, b| b.1.total_cmp(&a.1).then(a.0.cmp(&b.0)));
    Ok(out.into_iter().map(|v| v.0).collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn vector_matches_related_terms_and_respects_word_boundaries() {
        assert!(concepts::GROUPS.len() <= 64);
        let q = Embedding::new("显存 占用");
        assert!(q.matches(&Embedding::new("Reserve VRAM before starting a worker.")));
        assert!(!q.matches(&Embedding::new("CSV customer list.")));
        assert!(Embedding::new("items stock").matches(&Embedding::new("Items remaining.")));
        assert!(!Embedding::new("GPU").matches(&Embedding::new("notgpu")));
    }
}
