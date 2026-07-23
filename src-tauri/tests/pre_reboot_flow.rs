use kestrel_lib::{
    download_payload_to, finalize_and_stage, run_preflight_checks, shrink_c_drive, Credentials,
    InstallState,
};
use serde_json::Value;
use std::path::PathBuf;

/// End-to-end test of the entire pre-reboot flow.
///
/// This test exercises the same Rust commands the React frontend invokes, in
/// the same order, but with the `integration-test` Cargo feature enabled:
///
/// 1. Collect user choices and run preflight checks.
/// 2. Download (stubbed: a tiny marker file) the payload ISO.
/// 3. Shrink the C: drive (stubbed: no-op).
/// 4. Finalize staging: merge Wi-Fi / GPU data, build the staging tree, and
///    stop before the BCD/reboot step.
///
/// Run with:
///   cargo test --features integration-test
#[tokio::test]
async fn pre_reboot_flow_end_to_end() {
    // Clean up any artifacts left by a previous run so assertions are fresh.
    let temp = std::env::temp_dir();
    let _ = std::fs::remove_file(temp.join("install-config.json"));
    let _ = std::fs::remove_file(temp.join("kestrel-installer.iso"));
    let _ = std::fs::remove_dir_all(temp.join("kestrel-staging-test"));

    let state = InstallState {
        install_type: Some("alongside".to_string()),
        software_pack: Some("free".to_string()),
        credentials: Credentials {
            username: "kestrel-user".to_string(),
            password: "hunter2".to_string(),
        },
        partition_size: 40,
    };

    // Step 1: preflight writes install-config.json.
    run_preflight_checks(state.clone()).expect("preflight checks should pass in test mode");

    let config_path = temp.join("install-config.json");
    assert!(config_path.exists(), "install-config.json should be created");

    let config_before: Value = serde_json::from_str(
        &std::fs::read_to_string(&config_path).expect("read config"),
    )
    .expect("parse config");
    assert_eq!(config_before["installType"], "alongside");
    assert_eq!(config_before["softwarePack"], "free");
    assert_eq!(config_before["credentials"]["username"], "kestrel-user");

    // Step 2: payload download (stubbed to a tiny file).
    let iso_path = temp.join("kestrel-installer.iso");
    let downloaded = download_payload_to(&iso_path, |_downloaded, _total| {
        // Progress callback: no-op in the test harness.
    })
    .await
    .expect("payload download should succeed in test mode");
    assert_eq!(PathBuf::from(downloaded), iso_path);
    assert!(iso_path.exists(), "payload ISO should exist");

    // Step 3: C: drive shrink (stubbed: no-op).
    shrink_c_drive(state.partition_size as u64)
        .expect("C: drive shrink should succeed in test mode");

    // Step 4: finalize staging — merges Wi-Fi/GPU, builds staging tree, stops
    // before BCD/reboot because this is a debug/test build.
    finalize_and_stage().expect("finalize_and_stage should succeed in test mode");

    // Verify the config was enriched with Wi-Fi/GPU fields.
    let config_after: Value = serde_json::from_str(
        &std::fs::read_to_string(&config_path).expect("read updated config"),
    )
    .expect("parse updated config");
    assert!(config_after.get("gpuVendor").is_some(), "gpuVendor should be added");
    assert!(config_after.get("wifiSSID").is_some(), "wifiSSID should be added");
    assert!(config_after.get("wifiPassword").is_some(), "wifiPassword should be added");

    // Verify the staging tree was written to the temp test root.
    let staging_root = temp.join("kestrel-staging-test");
    assert!(staging_root.exists(), "staging root should exist");
    assert!(staging_root.join("EFI").join("BOOT").join("grub.cfg").exists());
    assert!(staging_root.join("boot").join("initrd.img").exists());
    assert!(staging_root.join("live-bridge.sh").exists());
    assert!(staging_root.join("disk.sh").exists());
    assert!(staging_root.join("bootstrap.sh").exists());
    assert!(staging_root.join("drivers.sh").exists());
    assert!(staging_root.join("bootloader.sh").exists());
    assert!(staging_root.join("network.sh").exists());
    assert!(staging_root.join("first-boot.sh").exists());
    assert!(staging_root.join("first-boot.desktop").exists());
    assert!(staging_root.join("install-config.json").exists());

    // The initrd should have the autorun archive appended.
    let initrd = std::fs::read(staging_root.join("boot").join("initrd.img"))
        .expect("read initrd");
    let autorun = b"lib/dracut/hooks/pre-pivot/99-kestrel.sh";
    assert!(
        initrd.windows(autorun.len()).any(|window| window == autorun.as_slice()),
        "initrd should contain the Kestrel pre-pivot hook"
    );
}
