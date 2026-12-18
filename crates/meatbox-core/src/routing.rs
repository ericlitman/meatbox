use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Project {
    pub project_id: String,
    pub slug: String,
    pub display_name: String,
    pub mark: Option<String>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Alias {
    pub alias_id: String,
    pub project_id: String,
    pub alias: String,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum BindingKind {
    GitRepo,
    GitRemote,
    GitBranch,
    GitCommonDir,
    ExactPath,
    Workspace,
    T3Project,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Source {
    pub kind: BindingKind,
    pub value: String,
    pub environment_id: Option<String>,
    pub subtree_rel_path: Option<String>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Binding {
    pub binding_id: String,
    pub project_id: String,
    #[serde(flatten)]
    pub source: Source,
}

#[derive(Default, Debug, Deserialize, Serialize)]
pub struct Directory {
    pub projects: Vec<Project>,
    pub aliases: Vec<Alias>,
    pub bindings: Vec<Binding>,
}

#[derive(Default)]
pub struct Target<'a> {
    pub explicit: Option<&'a str>,
    pub project: Option<&'a str>,
    pub sources: &'a [Source],
    pub permission: bool,
    pub current_project_id: Option<&'a str>,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Resolution {
    pub project_id: String,
    pub requires_confirmation: bool,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct Rejection {
    pub code: &'static str,
    pub options: Vec<String>,
    pub fix: &'static str,
}

impl Directory {
    pub fn resolve(
        &self,
        target: Target<'_>,
        permitted: impl Fn(&str) -> bool,
    ) -> Result<Resolution, Rejection> {
        let allowed = || self.projects.iter().filter(|p| permitted(&p.project_id));
        let reject = |code| {
            let mut options: Vec<_> = allowed().map(|p| p.slug.clone()).collect();
            options.sort();
            Rejection {
                code,
                options,
                fix: "Repeat with -p and one of the listed projects.",
            }
        };
        let named = |name: &str| {
            let exact = |field: fn(&Project) -> &str| {
                self.projects.iter().find(|project| field(project) == name)
            };
            match (exact(|p| &p.project_id), exact(|p| &p.slug)) {
                (Some(id), Some(slug)) if id.project_id != slug.project_id => {
                    return Err(reject("project_ambiguous"));
                }
                (Some(project), _) | (None, Some(project)) => {
                    return Ok(project.project_id.as_str());
                }
                (None, None) => {}
            }
            let mut ids = BTreeSet::new();
            for project in &self.projects {
                if name == project.display_name || project.slug.rsplit('/').next() == Some(name) {
                    ids.insert(project.project_id.as_str());
                }
            }
            for alias in &self.aliases {
                if alias.alias == name {
                    ids.insert(alias.project_id.as_str());
                }
            }
            match ids.len() {
                0 => Err(reject("project_unknown")),
                1 => Ok(ids.pop_first().unwrap()),
                _ => Err(reject("project_ambiguous")),
            }
        };
        let id = if let Some(name) = target.explicit.or(target.project) {
            let id = named(name)?;
            if let Some(other) = target.project {
                if named(other)? != id {
                    return Err(reject("project_mismatch"));
                }
            }
            id
        } else if target.permission {
            return Err(reject("project_required"));
        } else if let Some(mut ids) = self.matching(target.sources) {
            if ids.len() != 1 {
                return Err(reject("project_ambiguous"));
            }
            ids.pop_first().unwrap()
        } else {
            let mut choices = allowed();
            let only = choices.next().ok_or_else(|| reject("project_unknown"))?;
            if choices.next().is_some() {
                return Err(reject("project_ambiguous"));
            }
            &only.project_id
        };
        if !permitted(id) {
            return Err(reject("project_forbidden"));
        }
        Ok(Resolution {
            project_id: id.to_owned(),
            requires_confirmation: target.current_project_id.is_some_and(|prior| prior != id),
        })
    }

    fn matching(&self, sources: &[Source]) -> Option<BTreeSet<&str>> {
        sources
            .iter()
            .filter_map(|observed| {
                let mut ids = BTreeSet::new();
                let mut depth = 0;
                for binding in &self.bindings {
                    let source = &binding.source;
                    if source.kind != observed.kind
                        || source.value != observed.value
                        || source.environment_id != observed.environment_id
                            && !(source.kind == BindingKind::GitCommonDir
                                && source.environment_id.is_none())
                    {
                        continue;
                    }
                    let path = source.subtree_rel_path.as_deref().unwrap_or("");
                    let observed_path = observed.subtree_rel_path.as_deref().unwrap_or("");
                    if path.len() < depth || !std::path::Path::new(observed_path).starts_with(path)
                    {
                        continue;
                    }
                    if path.len() > depth {
                        ids.clear();
                        depth = path.len();
                    }
                    ids.insert(binding.project_id.as_str());
                }
                (!ids.is_empty()).then_some(ids)
            })
            .reduce(|mut common, ids| {
                common.retain(|id| ids.contains(id));
                common
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tear_pbt::test]
    fn routing_is_order_independent(repo: String, reverse: bool) {
        let mut directory = Directory::default();
        let source = Source {
            kind: BindingKind::GitRepo,
            value: repo,
            environment_id: None,
            subtree_rel_path: None,
        };
        for id in ["a", "b"] {
            directory.projects.push(Project {
                project_id: id.into(),
                slug: format!("demo/{id}"),
                display_name: id.into(),
                mark: None,
            });
            directory.bindings.push(Binding {
                binding_id: id.into(),
                project_id: id.into(),
                source: source.clone(),
            });
        }
        if reverse {
            directory.projects.reverse();
            directory.bindings.reverse();
        }
        let target = || Target {
            sources: std::slice::from_ref(&source),
            ..Default::default()
        };
        let error = directory.resolve(target(), |id| id == "a").unwrap_err();
        assert_eq!(error.code, "project_ambiguous");
        assert_eq!(error.options, ["demo/a"]);
        let choice = Target {
            explicit: Some("demo/b"),
            current_project_id: Some("a"),
            ..target()
        };
        let result = directory.resolve(choice, |_| true).unwrap();
        assert_eq!(result.project_id, "b");
        assert!(result.requires_confirmation);
        directory
            .bindings
            .iter_mut()
            .find(|b| b.project_id == "b")
            .unwrap()
            .source
            .subtree_rel_path = Some("src".into());
        assert_eq!(
            directory.resolve(target(), |_| true).unwrap().project_id,
            "a"
        );
        let nested = Source {
            subtree_rel_path: Some("src/lib".into()),
            ..source.clone()
        };
        let target = Target {
            sources: &[nested],
            ..Default::default()
        };
        assert_eq!(directory.resolve(target, |_| true).unwrap().project_id, "b");
        for (id, slug) in [("c", "team/x"), ("d", "x"), ("e", "d")] {
            directory.projects.push(Project {
                project_id: id.into(),
                slug: slug.into(),
                display_name: id.into(),
                mark: None,
            });
        }
        let exact = Target {
            explicit: Some("x"),
            ..Default::default()
        };
        assert_eq!(directory.resolve(exact, |_| true).unwrap().project_id, "d");
        let clash = Target {
            explicit: Some("d"),
            ..Default::default()
        };
        let error = directory.resolve(clash, |_| true).unwrap_err();
        assert_eq!(error.code, "project_ambiguous");
    }
}
