//! The paths a paired browser sends for an artifact's files pass the route
//! check (test/fixtures/artifact-file-selectors.json, shared with the web
//! client's and the daemon's tests).

use crate::companion::routes::valid_path;
use http::Uri;
use std::str::FromStr;

const FIXTURE: &str = include_str!("../../../test/fixtures/artifact-file-selectors.json");

#[test]
fn every_artifact_file_target_passes_the_route_check() {
    let fixture: serde_json::Value = serde_json::from_str(FIXTURE).expect("fixture is JSON");
    let reads = fixture["reads"].as_array().expect("reads");
    assert_ne!(reads.len(), 0);
    for read in reads {
        let target = read["target"].as_str().expect("target");
        // The web client strips `/api` before the request reaches iroh.
        let path = target.strip_prefix("/api").expect(target);
        let uri = Uri::from_str(path).expect(target);
        assert!(valid_path(&uri), "{target}");
    }
}
