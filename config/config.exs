import Config

# Non-secret defaults only. SMTP credentials and the encryption passphrase are
# never stored here — see EncryptDecryptTool.Config for the precedence order
# (CLI flag > environment variable > user config file > these defaults).
config :encrypt_decrypt_tool,
  kdf_iterations: 600_000,
  smtp_port: 587

config :swoosh, :api_client, false
