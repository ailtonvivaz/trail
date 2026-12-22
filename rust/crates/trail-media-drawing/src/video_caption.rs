use trail_runtime::ScreenVideoCaption;

/// One caption of an exported video, in seconds of the video.
#[derive(Debug, Clone, PartialEq)]
pub struct VideoCaption {
    pub text: String,
    pub start: f64,
    pub end: f64,
    /// When the voice would have said the whole text, when it was cut short before; else `None`.
    pub whole_end: Option<f64>,
}

impl VideoCaption {
    pub fn new(text: impl Into<String>, start: f64, end: f64) -> Self {
        Self { text: text.into(), start, end, whole_end: None }
    }
}

impl From<&ScreenVideoCaption> for VideoCaption {
    fn from(caption: &ScreenVideoCaption) -> Self {
        Self {
            text: caption.text.clone(),
            start: caption.start as f64 / 1e9,
            end: caption.end as f64 / 1e9,
            whole_end: caption.whole_end.map(|end| end as f64 / 1e9),
        }
    }
}
