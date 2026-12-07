///|
// P0-6：import_box 遇重复 event.id 应拒绝（否则 rebuild 重复应用）。
test "import_box rejects duplicate event id" {
  let data = "LOOMDB1\ntask|p0-dupimport\nevent|1|agent:a|agent:a#1|fact|s|p|v\nevent|1|agent:a|agent:a#1|fact|s|p|v\n"
  match @loomdb.import_box(data, "agent:a") {
    Ok(_) => abort("expected E_IMPORT_FAILED on duplicate event id")
    Err(error) => assert_eq(error.code(), "E_IMPORT_FAILED")
  }
}
