defmodule EncryptDecryptTool.Delivery do
  @moduledoc """
  Emails a Google Drive download link via SMTP (Swoosh + gen_smtp). Only
  ever a link, never the encrypted file as an attachment — that would defeat
  the point of using Drive to get past Gmail's ~25MB attachment cap.
  """
  import Swoosh.Email

  alias EncryptDecryptTool.{Config, Mailer}

  @doc """
  Emails `link` to `to`. Requires SMTP settings resolvable via
  `EncryptDecryptTool.Config`; pass `project_dir: dir` in `opts` so a
  `.edt.exs` there can override them.
  """
  def send_link(link, to, opts \\ []) do
    subject = opts[:subject] || "Encrypted archive (download link)"

    body =
      opts[:body] ||
        "Download: #{link}\n\n" <>
          "It's encrypted with encrypt-decrypt-tool. Once downloaded:\n" <>
          "edt decrypt <the downloaded file> --out archive.zip && " <>
          "edt unpack --zip archive.zip --out <folder>\n" <>
          "(or, if you're pulling into a directory that already ran `edt push`: edt pull --dir <folder>)"

    settings = Config.smtp_settings(opts[:project_dir])

    with :ok <- validate(settings) do
      configure_mailer(settings)

      email =
        new()
        |> to(to)
        |> from(settings.from)
        |> subject(subject)
        |> text_body(body)

      case Mailer.deliver(email) do
        {:ok, _meta} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp configure_mailer(settings) do
    Application.put_env(:encrypt_decrypt_tool, EncryptDecryptTool.Mailer,
      adapter: Swoosh.Adapters.SMTP,
      relay: settings.relay,
      port: settings.port,
      username: settings.username,
      password: settings.password,
      tls: :always,
      auth: :always,
      retries: 1
    )
  end

  defp validate(%{relay: r, username: u, password: p, from: f}) do
    missing =
      [relay: r, username: u, password: p, from_email: f]
      |> Enum.filter(fn {_k, v} -> is_nil(v) or v == "" end)
      |> Enum.map(&elem(&1, 0))

    if missing == [] do
      :ok
    else
      {:error,
       "missing SMTP config: #{Enum.join(missing, ", ")}. " <>
         "Set env vars (EDT_SMTP_HOST/EDT_SMTP_USER/EDT_SMTP_PASS/EDT_FROM_EMAIL) " <>
         "or create #{EncryptDecryptTool.Config.path()} — see README."}
    end
  end
end
