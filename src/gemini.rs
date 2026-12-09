//! Native Gemini routing only: content and thought signatures never enter an adapter.

#[derive(Clone, Debug)]
pub struct Generation {
    pub model: String,
    pub streaming: bool,
}

impl Generation {
    pub fn parse(model_action: &str, query: Option<&str>) -> Result<Self, String> {
        let (model, action) = model_action
            .rsplit_once(':')
            .ok_or("Expected a Gemini generation action")?;
        validate_model(model)?;
        let streaming = match action {
            "generateContent" => false,
            "streamGenerateContent" => true,
            _ => {
                return Err(
                    "Supported Gemini actions are generateContent and streamGenerateContent"
                        .to_owned(),
                );
            }
        };
        // URL credentials must never reach Provider requests or activity paths.
        // SSE is the only streaming representation this surface observes.
        if let Some(query) = query.filter(|query| !query.is_empty())
            && (query != "alt=sse" || !streaming)
        {
            return Err("Gemini accepts only alt=sse on streaming requests; send the Gateway key in x-goog-api-key or Authorization: Bearer".to_owned());
        }
        Ok(Self {
            model: model.to_owned(),
            streaming,
        })
    }
}

pub fn validate_model(model: &str) -> Result<(), String> {
    if model.is_empty()
        || model
            .split('/')
            .any(|segment| segment.is_empty() || matches!(segment, "." | ".."))
        || !model
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"-._/".contains(&byte))
    {
        return Err("Gemini model IDs must contain safe, non-empty path segments".to_owned());
    }
    Ok(())
}

pub fn generation_path(model: &str, streaming: bool) -> String {
    // A configured Gemini target may be a model ID or the native resource name
    // returned by Google (models/ID). Only that protocol-owned resource prefix
    // is supplied here; other namespace segments remain part of the ID.
    let resource = if model.starts_with("models/") {
        model.to_owned()
    } else {
        format!("models/{model}")
    };
    if streaming {
        format!("/v1/{resource}:streamGenerateContent?alt=sse")
    } else {
        format!("/v1/{resource}:generateContent")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn model_resource_prefix_is_not_duplicated() {
        for model in ["gemini4-xxx", "models/gemini4-xxx"] {
            assert_eq!(
                generation_path(model, false),
                "/v1/models/gemini4-xxx:generateContent"
            );
            assert_eq!(
                generation_path(model, true),
                "/v1/models/gemini4-xxx:streamGenerateContent?alt=sse"
            );
        }
        assert_eq!(
            generation_path("google/model", false),
            "/v1/models/google/model:generateContent"
        );
        assert_eq!(
            generation_path("models/models/model", false),
            "/v1/models/models/model:generateContent"
        );
    }

    #[test]
    fn generation_actions_and_paths_are_explicit() {
        let request = Generation::parse(
            "provider/google/model:streamGenerateContent",
            Some("alt=sse"),
        )
        .unwrap();
        assert!(request.streaming);
        assert_eq!(request.model, "provider/google/model");
        assert_eq!(
            generation_path("google/model", true),
            "/v1/models/google/model:streamGenerateContent?alt=sse"
        );
        for value in [
            "p/x:countTokens",
            "p/x",
            "p/../x:generateContent",
            "p/x?key=secret:generateContent",
            "p/%2Fx:generateContent",
            "p//x:generateContent",
        ] {
            assert!(Generation::parse(value, None).is_err(), "{value}");
        }
        assert!(Generation::parse("p/x:generateContent", Some("key=secret")).is_err());
        assert!(Generation::parse("p/x:streamGenerateContent", Some("alt=json")).is_err());
        assert!(
            !Generation::parse("alias:generateContent", None)
                .unwrap()
                .streaming
        );
    }
}
