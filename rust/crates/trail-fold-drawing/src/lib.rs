//! A foldable's 3D model, drawn by the Swift library that uses RealityKit
//! (`rust/swift/TrailFoldDrawing`), loaded into this process.
#![cfg(target_os = "macos")]

mod fold_drawing;
mod native;
mod request;

pub use fold_drawing::FoldDrawing;
