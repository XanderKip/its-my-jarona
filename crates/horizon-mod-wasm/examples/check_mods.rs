//! Loads built packages with the game's own wasm loader and prints what it refuses.
use horizon_mod_wasm::{WasmPackage, load};
use std::path::PathBuf;

fn main() {
    let mut args = std::env::args_os().skip(1);
    let std_member = std::fs::read(args.next().expect("std path")).expect("read std");
    let packages = args
        .map(|arg| {
            let path = PathBuf::from(arg);
            let package = horizon_mod_package::Package::read(&path).expect("read package");
            WasmPackage {
                manifest: package.manifest.clone(),
                module: package.wasm(&path).expect("no wasm module"),
            }
        })
        .collect::<Vec<_>>();
    let ids: Vec<_> = packages.iter().map(|p| p.manifest.id.clone()).collect();
    let loaded = load(&std_member, packages);
    for id in ids {
        match loaded.refused.iter().find(|(refused, _)| *refused == id) {
            Some((_, why)) => println!("CHECK {id}: REFUSED: {why}"),
            None => println!("CHECK {id}: loads"),
        }
    }
}
