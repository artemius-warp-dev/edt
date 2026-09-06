defmodule EncryptDecryptTool.Mailer do
  @moduledoc """
  Swoosh mailer using the SMTP adapter (backed by `:gen_smtp`). Config is
  injected at runtime by `EncryptDecryptTool.Delivery` from
  `EncryptDecryptTool.Config`, rather than compiled in — this is a CLI tool,
  not a Phoenix app, and credentials come from env vars / a user config file.
  """
  use Swoosh.Mailer, otp_app: :encrypt_decrypt_tool
end
