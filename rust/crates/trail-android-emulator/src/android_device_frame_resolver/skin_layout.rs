//! The Emulator skin `layout` file: its syntax and the plan it gives for one layout.

use trail_runtime::{DeviceFrameCornerRadii, ScreenOrientation, ScreenPixelSize, ScreenRect};

use super::{AndroidDeviceFrameResolutionError as Error, FrameFailure};

/// How a `layout` file's `layouts { … }` block is chosen.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum AndroidSkinLayoutSelection {
    /// A flat skin: the block named after the screen orientation.
    Orientation(ScreenOrientation),
    /// A posture folder (`closed/`, `default/`) already fixes the panel, so the block's name is
    /// not an orientation claim (the inner panel's art is a `landscape` layout holding a
    /// `portrait` part). The folder must declare exactly one layout.
    SoleDeclaredLayout,
}

pub(super) struct AndroidAVDSkinLayout {
    roots: Vec<AndroidSkinSyntaxNode>,
}

impl AndroidAVDSkinLayout {
    pub(super) fn parse(data: &[u8]) -> Result<Self, Error> {
        let text = std::str::from_utf8(data).map_err(|_| Error::InvalidLayoutEncoding)?;
        let mut parser = AndroidSkinSyntaxParser::new(text);
        Ok(Self { roots: parser.parse()? })
    }

    /// The one artwork part `layout` places (every part but the display's `device`).
    fn art_part_name(layout: &AndroidSkinSyntaxNode) -> Result<String, Error> {
        let art_parts: Vec<&str> = layout
            .children
            .iter()
            .filter_map(|child| {
                if !child.name.starts_with("part") {
                    return None;
                }
                child.property("name").filter(|name| *name != "device")
            })
            .collect();
        match art_parts.as_slice() {
            [only] => Ok((*only).to_owned()),
            _ => Err(Error::MissingLayoutPart("artwork".to_owned())),
        }
    }

    pub(super) fn plan(&self, selection: &AndroidSkinLayoutSelection) -> Result<AndroidAVDSkinPlan, FrameFailure> {
        let (Some(parts), Some(layouts)) = (self.root("parts"), self.root("layouts")) else {
            return Err(Error::MissingLayoutVariant("parts/layouts".to_owned()).into());
        };
        let Some(display) = parts.child("device").and_then(|device| device.child("display")) else {
            return Err(Error::MissingLayoutVariant("parts/layouts".to_owned()).into());
        };
        let (variant_layout, art_name) = match selection {
            AndroidSkinLayoutSelection::Orientation(orientation) => {
                let layout_name = match orientation {
                    ScreenOrientation::Portrait => "portrait",
                    ScreenOrientation::Landscape => "landscape",
                    ScreenOrientation::Unknown => return Err(Error::UnknownScreenOrientation.into()),
                };
                let Some(found) = layouts.child(layout_name) else {
                    return Err(Error::MissingLayoutVariant(layout_name.to_owned()).into());
                };
                // The art part is the one named after the layout when the layout places it (a skin
                // may place more parts, as controls); otherwise the layout's only art part: Pixel
                // Tablet's `landscape` layout places the part called `portrait`.
                let places_namesake = found
                    .children
                    .iter()
                    .any(|child| child.name.starts_with("part") && child.property("name") == Some(layout_name));
                let art_name = if places_namesake && parts.child(layout_name).is_some() {
                    layout_name.to_owned()
                } else {
                    Self::art_part_name(found)?
                };
                (found, art_name)
            }
            AndroidSkinLayoutSelection::SoleDeclaredLayout => {
                let [found] = layouts.children.as_slice() else {
                    return Err(Error::MissingLayoutVariant("sole".to_owned()).into());
                };
                (found, Self::art_part_name(found)?)
            }
        };
        let Some((variant_part, background_image_name)) = parts.child(&art_name).and_then(|variant_part| {
            let image = variant_part.child("background")?.property("image")?;
            Some((variant_part, image.to_owned()))
        }) else {
            return Err(Error::MissingLayoutVariant(art_name).into());
        };

        let frame_width = variant_layout.integer_property("width")?;
        let frame_height = variant_layout.integer_property("height")?;
        let display_width = display.double_property("width")?;
        let display_height = display.double_property("height")?;
        let display_x = display.double_property("x")?;
        let display_y = display.double_property("y")?;
        let device_part = variant_layout.part("device")?;
        let device_x = device_part.double_property("x")?;
        let device_y = device_part.double_property("y")?;
        let device_rotation = device_part.rotation()?;
        let art_part = variant_layout.part(&art_name)?;
        let art_x = art_part.double_property("x")?;
        let art_y = art_part.double_property("y")?;
        if art_part.rotation()? != 0 {
            return Err(Error::RotatedArtworkPart.into());
        }
        let radius = display.optional_double_property("corner_radius")?.unwrap_or(0.0);
        let corner_radii = DeviceFrameCornerRadii::new(radius, radius, radius, radius)?;
        let display_rect = Self::transformed_display_rect(
            DisplayPlacement { x: display_x, y: display_y, width: display_width, height: display_height },
            device_x,
            device_y,
            device_rotation,
        )?;
        let mask_image_name =
            variant_part.child("foreground").and_then(|foreground| foreground.property("mask")).map(str::to_owned);
        AndroidAVDSkinPlan::new(
            ScreenPixelSize::new(frame_width, frame_height)?,
            display_rect,
            AndroidFramePoint { x: art_x, y: art_y },
            background_image_name,
            mask_image_name,
            corner_radii,
        )
    }

    fn root(&self, name: &str) -> Option<&AndroidSkinSyntaxNode> {
        self.roots.iter().find(|root| root.name == name)
    }

    fn transformed_display_rect(
        display: DisplayPlacement,
        device_x: f64,
        device_y: f64,
        rotation: i64,
    ) -> Result<ScreenRect, FrameFailure> {
        let rect = match rotation {
            0 => ScreenRect::new(device_x + display.x, device_y + display.y, display.width, display.height),
            1 => ScreenRect::new(
                device_x - display.y - display.height,
                device_y + display.x,
                display.height,
                display.width,
            ),
            2 => ScreenRect::new(
                device_x - display.x - display.width,
                device_y - display.y - display.height,
                display.width,
                display.height,
            ),
            3 => ScreenRect::new(
                device_x + display.y,
                device_y - display.x - display.width,
                display.height,
                display.width,
            ),
            _ => return Err(Error::UnsupportedDeviceRotation(rotation).into()),
        };
        Ok(rect?)
    }
}

/// The display's rectangle inside the `device` part, before the part's rotation.
#[derive(Debug, Clone, Copy)]
struct DisplayPlacement {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
}

pub(super) struct AndroidAVDSkinPlan {
    pub(super) frame_size: ScreenPixelSize,
    pub(super) display_rect: ScreenRect,
    artwork_origin: AndroidFramePoint,
    pub(super) background_image_name: String,
    pub(super) mask_image_name: Option<String>,
    pub(super) corner_radii: DeviceFrameCornerRadii,
}

impl AndroidAVDSkinPlan {
    fn new(
        frame_size: ScreenPixelSize,
        display_rect: ScreenRect,
        artwork_origin: AndroidFramePoint,
        background_image_name: String,
        mask_image_name: Option<String>,
        corner_radii: DeviceFrameCornerRadii,
    ) -> Result<Self, FrameFailure> {
        if !(display_rect.x + display_rect.width <= frame_size.width as f64
            && display_rect.y + display_rect.height <= frame_size.height as f64)
        {
            return Err(Error::DisplayOutsideFrame.into());
        }
        Ok(Self { frame_size, display_rect, artwork_origin, background_image_name, mask_image_name, corner_radii })
    }

    pub(super) fn background_destination(&self, image_size: ScreenPixelSize) -> Result<ScreenRect, FrameFailure> {
        let frame_width = self.frame_size.width as f64;
        let frame_height = self.frame_size.height as f64;
        if image_size == self.frame_size {
            return Ok(ScreenRect::new(0.0, 0.0, frame_width, frame_height)?);
        }
        let destination = ScreenRect::new(
            self.artwork_origin.x,
            self.artwork_origin.y,
            image_size.width as f64,
            image_size.height as f64,
        )?;
        if !(destination.x + destination.width <= frame_width && destination.y + destination.height <= frame_height) {
            return Err(Error::BackgroundOutsideFrame.into());
        }
        Ok(destination)
    }

    pub(super) fn mask_destination(&self, image_size: ScreenPixelSize) -> Result<ScreenRect, FrameFailure> {
        if image_size.width == self.display_rect.width as i64 && image_size.height == self.display_rect.height as i64 {
            return Ok(self.display_rect);
        }
        if image_size == self.frame_size {
            return Ok(ScreenRect::new(0.0, 0.0, self.frame_size.width as f64, self.frame_size.height as f64)?);
        }
        Err(Error::UnsupportedMaskDimensions.into())
    }
}

#[derive(Debug, Clone, Copy)]
struct AndroidFramePoint {
    x: f64,
    y: f64,
}

#[derive(Debug, Clone)]
struct AndroidSkinSyntaxNode {
    name: String,
    values: Vec<String>,
    children: Vec<AndroidSkinSyntaxNode>,
}

impl AndroidSkinSyntaxNode {
    fn child(&self, name: &str) -> Option<&Self> {
        self.children.iter().find(|child| child.name == name)
    }

    fn property(&self, name: &str) -> Option<&str> {
        self.child(name)?.values.first().map(String::as_str)
    }

    fn double_property(&self, name: &str) -> Result<f64, Error> {
        self.property(name)
            .and_then(|raw| raw.parse::<f64>().ok())
            .filter(|value| value.is_finite())
            .ok_or_else(|| Error::InvalidLayoutValue(name.to_owned()))
    }

    fn optional_double_property(&self, name: &str) -> Result<Option<f64>, Error> {
        if self.property(name).is_none() {
            return Ok(None);
        }
        self.double_property(name).map(Some)
    }

    fn integer_property(&self, name: &str) -> Result<i64, Error> {
        let value = self.double_property(name)?;
        if !(value > 0.0 && value.round() == value && value <= i64::MAX as f64) {
            return Err(Error::InvalidLayoutValue(name.to_owned()));
        }
        Ok(value as i64)
    }

    fn part(&self, desired_name: &str) -> Result<&Self, Error> {
        self.children
            .iter()
            .find(|child| child.name.starts_with("part") && child.property("name") == Some(desired_name))
            .ok_or_else(|| Error::MissingLayoutPart(desired_name.to_owned()))
    }

    fn rotation(&self) -> Result<i64, Error> {
        let Some(raw) = self.property("rotation") else { return Ok(0) };
        raw.parse::<i64>()
            .ok()
            .filter(|value| (0..=3).contains(value))
            .ok_or_else(|| Error::InvalidLayoutValue("rotation".to_owned()))
    }
}

struct AndroidSkinSyntaxParser {
    tokens: Vec<AndroidSkinSyntaxToken>,
    index: usize,
}

impl AndroidSkinSyntaxParser {
    fn new(text: &str) -> Self {
        Self { tokens: AndroidSkinLexer::tokenize(text), index: 0 }
    }

    fn parse(&mut self) -> Result<Vec<AndroidSkinSyntaxNode>, Error> {
        self.parse_block(false)
    }

    fn parse_block(&mut self, until_closing_brace: bool) -> Result<Vec<AndroidSkinSyntaxNode>, Error> {
        let mut nodes: Vec<AndroidSkinSyntaxNode> = Vec::new();
        while self.index < self.tokens.len() {
            self.consume_newlines();
            if self.index >= self.tokens.len() {
                break;
            }
            if self.tokens[self.index] == AndroidSkinSyntaxToken::CloseBrace {
                if !until_closing_brace {
                    return Err(Error::MalformedLayout);
                }
                self.index += 1;
                return Ok(nodes);
            }
            let AndroidSkinSyntaxToken::Word(name) = self.tokens[self.index].clone() else {
                return Err(Error::MalformedLayout);
            };
            self.index += 1;
            let mut values: Vec<String> = Vec::new();
            while self.index < self.tokens.len() {
                match self.tokens[self.index].clone() {
                    AndroidSkinSyntaxToken::Word(value) => {
                        values.push(value);
                        self.index += 1;
                    }
                    AndroidSkinSyntaxToken::OpenBrace => {
                        self.index += 1;
                        if !values.is_empty() {
                            return Err(Error::MalformedLayout);
                        }
                        let children = self.parse_block(true)?;
                        nodes.push(AndroidSkinSyntaxNode { name: name.clone(), values: Vec::new(), children });
                        self.consume_newlines();
                    }
                    AndroidSkinSyntaxToken::NewLine => {
                        self.index += 1;
                        nodes.push(AndroidSkinSyntaxNode {
                            name: name.clone(),
                            values: std::mem::take(&mut values),
                            children: Vec::new(),
                        });
                        self.consume_newlines();
                    }
                    AndroidSkinSyntaxToken::CloseBrace => {
                        nodes.push(AndroidSkinSyntaxNode {
                            name: name.clone(),
                            values: std::mem::take(&mut values),
                            children: Vec::new(),
                        });
                        if until_closing_brace {
                            self.index += 1;
                            return Ok(nodes);
                        }
                        return Err(Error::MalformedLayout);
                    }
                }
                // A node of this name ends the statement, including one an earlier statement left.
                if nodes.last().is_some_and(|last| last.name == name) {
                    break;
                }
            }
            if self.index == self.tokens.len() && nodes.last().is_none_or(|last| last.name != name) {
                nodes.push(AndroidSkinSyntaxNode { name, values, children: Vec::new() });
            }
        }
        if until_closing_brace {
            return Err(Error::MalformedLayout);
        }
        Ok(nodes)
    }

    fn consume_newlines(&mut self) {
        while self.index < self.tokens.len() && self.tokens[self.index] == AndroidSkinSyntaxToken::NewLine {
            self.index += 1;
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum AndroidSkinSyntaxToken {
    Word(String),
    OpenBrace,
    CloseBrace,
    NewLine,
}

/// One unit the lexer reads: a character, or a CR LF pair, which reads as one character that is
/// whitespace and not a line end.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LexUnit {
    Character(char),
    CarriageReturnLineFeed,
}

struct AndroidSkinLexer;

impl AndroidSkinLexer {
    fn units(text: &str) -> Vec<LexUnit> {
        let mut units = Vec::with_capacity(text.len());
        let mut characters = text.chars().peekable();
        while let Some(character) = characters.next() {
            if character == '\r' && characters.peek() == Some(&'\n') {
                characters.next();
                units.push(LexUnit::CarriageReturnLineFeed);
            } else {
                units.push(LexUnit::Character(character));
            }
        }
        units
    }

    fn tokenize(text: &str) -> Vec<AndroidSkinSyntaxToken> {
        let mut result: Vec<AndroidSkinSyntaxToken> = Vec::new();
        let mut buffer = String::new();
        let mut quote: Option<char> = None;
        let units = Self::units(text);
        let mut index = 0;

        fn flush(buffer: &mut String, result: &mut Vec<AndroidSkinSyntaxToken>) {
            if buffer.is_empty() {
                return;
            }
            result.push(AndroidSkinSyntaxToken::Word(std::mem::take(buffer)));
        }
        fn push_newline(result: &mut Vec<AndroidSkinSyntaxToken>) {
            if result.last() != Some(&AndroidSkinSyntaxToken::NewLine) {
                result.push(AndroidSkinSyntaxToken::NewLine);
            }
        }
        fn append(buffer: &mut String, unit: LexUnit) {
            match unit {
                LexUnit::Character(character) => buffer.push(character),
                LexUnit::CarriageReturnLineFeed => buffer.push_str("\r\n"),
            }
        }

        while index < units.len() {
            let unit = units[index];
            if let Some(active_quote) = quote {
                if unit == LexUnit::Character(active_quote) {
                    flush(&mut buffer, &mut result);
                    quote = None;
                } else {
                    append(&mut buffer, unit);
                }
                index += 1;
                continue;
            }
            match unit {
                LexUnit::Character(character @ ('"' | '\'')) => {
                    flush(&mut buffer, &mut result);
                    quote = Some(character);
                }
                LexUnit::Character('{') => {
                    flush(&mut buffer, &mut result);
                    result.push(AndroidSkinSyntaxToken::OpenBrace);
                }
                LexUnit::Character('}') => {
                    flush(&mut buffer, &mut result);
                    result.push(AndroidSkinSyntaxToken::CloseBrace);
                }
                LexUnit::Character('\n' | '\r') => {
                    flush(&mut buffer, &mut result);
                    push_newline(&mut result);
                }
                LexUnit::Character('#') => {
                    flush(&mut buffer, &mut result);
                    while index < units.len() && units[index] != LexUnit::Character('\n') {
                        index += 1;
                    }
                    push_newline(&mut result);
                    continue;
                }
                LexUnit::Character('/') if index + 1 < units.len() && units[index + 1] == LexUnit::Character('/') => {
                    flush(&mut buffer, &mut result);
                    while index < units.len() && units[index] != LexUnit::Character('\n') {
                        index += 1;
                    }
                    push_newline(&mut result);
                    continue;
                }
                LexUnit::CarriageReturnLineFeed => flush(&mut buffer, &mut result),
                LexUnit::Character(character) if character.is_whitespace() => flush(&mut buffer, &mut result),
                LexUnit::Character(character) => buffer.push(character),
            }
            index += 1;
        }
        flush(&mut buffer, &mut result);
        result
    }
}
