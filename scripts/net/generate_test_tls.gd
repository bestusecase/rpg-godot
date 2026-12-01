extends SceneTree

## Writes a throwaway self-signed certificate and key for the local WSS
## harness. The files live in the harness temp directory and are never tracked.
##
## Run:
##   godot --headless --path . -s res://scripts/net/generate_test_tls.gd \
##     -- --out-dir=/tmp/rpg-wss-tls

func _init() -> void:
	var out_dir := ""
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--out-dir="):
			out_dir = argument.substr("--out-dir=".length())
	if out_dir.is_empty():
		printerr("TEST TLS FAIL: missing --out-dir")
		quit(2)
		return

	var directory_error := DirAccess.make_dir_recursive_absolute(out_dir)
	if directory_error != OK:
		printerr("TEST TLS FAIL: could not create %s" % out_dir)
		quit(2)
		return

	var crypto := Crypto.new()
	var key := crypto.generate_rsa(2048)
	var certificate := crypto.generate_self_signed_certificate(
		key, "CN=localhost", "20200101000000", "20400101000000"
	)
	var cert_path := out_dir.path_join("test-cert.pem")
	var key_path := out_dir.path_join("test-key.pem")
	var cert_error := certificate.save(cert_path)
	var key_error := key.save(key_path, false)
	if cert_error != OK or key_error != OK:
		printerr("TEST TLS FAIL: could not write the certificate and key")
		quit(2)
		return

	print(
		"TEST TLS READY ",
		JSON.stringify({"cert": cert_path, "key": key_path})
	)
	quit(0)
