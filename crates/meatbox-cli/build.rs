use std::{
    env, fs,
    path::{Path, PathBuf},
};

fn collect(root: &Path, dir: &Path, files: &mut Vec<String>) {
    for entry in fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        if path.is_dir() {
            collect(root, &path, files);
        } else {
            let name = path.strip_prefix(root).unwrap();
            files.push(format!("({name:?}, include_bytes!({path:?}) as &[u8])"));
        }
    }
}

fn main() {
    println!("cargo:rerun-if-changed=../../skills/meatbox");
    let root = Path::new("../../skills/meatbox").canonicalize().unwrap();
    let mut files = vec![];
    collect(&root, &root, &mut files);
    files.sort();
    let output = PathBuf::from(env::var_os("OUT_DIR").unwrap()).join("skill.rs");
    fs::write(output, format!("&[{}]", files.join(","))).unwrap();
}
