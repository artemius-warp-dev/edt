defmodule EncryptDecryptTool.Sync do
  @moduledoc """
  Push/pull use cases: pack + encrypt + upload to Google Drive (optionally
  emailing a share link), and the reverse. Kept separate from `CLI` so the
  orchestration logic doesn't depend on argument parsing or console I/O.
  """

  alias EncryptDecryptTool.{Archive, Config, Crypto, Delivery, GoogleDrive}

  @doc "Packs, encrypts, and uploads `dir` to Google Drive. Returns `{:ok, message}` or `{:error, reason}`."
  def push(dir, opts) do
    keep? = opts[:keep] || false
    to = opts[:to] || Config.default_to(dir)
    name = default_zip_name(dir) <> ".enc"
    zip_path = tmp_path("zip")
    enc_path = zip_path <> ".enc"

    drive_opts = [folder_id: opts[:folder], project_dir: dir, file_id: opts[:file_id], name: name]

    result =
      with :ok <- GoogleDrive.ensure_authorized(project_dir: dir),
           {:ok, ^zip_path} <- Archive.pack(dir, zip_path, Config.exclude_patterns(dir)),
           :ok <-
             Crypto.encrypt_file(zip_path, enc_path, opts[:password], Config.kdf_iterations(dir)) do
        upload(enc_path, dir, name, drive_opts, to, opts[:subject])
      end

    cleanup([zip_path, enc_path], keep?)
    result
  end

  @doc """
  Downloads a Drive file into `dir`, decrypts, and unpacks it. The file is
  found via `opts[:file_id]`, else `dir`'s remembered `.edt-drive.exs`, else
  `opts[:name]`. Returns `{:ok, message}` or `{:error, reason}`.
  """
  def pull(dir, opts) do
    keep? = opts[:keep] || false

    with {:ok, file_id} <- resolve_file_id(opts, dir) do
      enc_path = tmp_path("enc")
      zip_path = Path.rootname(enc_path)

      result =
        with {:ok, ^enc_path} <- GoogleDrive.download_file(file_id, out: enc_path),
             :ok <-
               Crypto.decrypt_file(
                 enc_path,
                 zip_path,
                 opts[:password],
                 Config.kdf_iterations(dir)
               ),
             {:ok, files} <- Archive.unpack(zip_path, dir) do
          {:ok, "pulled, decrypted and unpacked -> #{dir}/ (#{length(files)} file(s))"}
        end

      cleanup([enc_path, zip_path], keep?)
      result
    end
  end

  @doc "The Drive filename `push` gives a directory's archive: `<basename>.zip.enc`."
  def default_zip_name(dir), do: Path.basename(Path.expand(dir)) <> ".zip"

  defp upload(enc_path, dir, name, drive_opts, nil, _subject) do
    with {:ok, _file_id} <- GoogleDrive.upload_file(enc_path, drive_opts) do
      {:ok,
       "packed, encrypted and pushed #{dir} -> Google Drive as #{inspect(name)}. " <>
         "Pull it elsewhere with: edt pull DIR --name #{name}"}
    end
  end

  defp upload(enc_path, dir, name, drive_opts, to, subject) do
    subject = subject || Config.default_subject(dir)

    with {:ok, %{link: link}} <- GoogleDrive.upload_and_share(enc_path, drive_opts),
         :ok <- Delivery.send_link(link, to, subject: subject, project_dir: dir) do
      {:ok,
       "packed, encrypted, pushed #{dir} -> Google Drive as #{inspect(name)}, and mailed " <>
         "the link to #{to}. Pull it elsewhere with: edt pull DIR --name #{name}"}
    end
  end

  defp resolve_file_id(opts, dir) do
    cond do
      opts[:file_id] ->
        {:ok, opts[:file_id]}

      id = GoogleDrive.remembered_file_id(dir) ->
        {:ok, id}

      opts[:name] ->
        GoogleDrive.find_file_by_name(normalize_drive_name(opts[:name]), project_dir: dir)

      true ->
        {:error, no_file_id_error(dir)}
    end
  end

  defp no_file_id_error(dir) do
    "no Google Drive file linked to #{dir} yet. Either run `edt push #{dir}` first, " <>
      "or if the file already exists on Drive (pushed from elsewhere), point at it by " <>
      "name: --name #{default_zip_name(dir)}.enc (or whatever `push` printed there)"
  end

  defp normalize_drive_name(name) do
    if String.ends_with?(name, ".zip.enc"), do: name, else: name <> ".zip.enc"
  end

  defp tmp_path(ext), do: Path.join(System.tmp_dir!(), "edt-#{rand_suffix()}.#{ext}")
  defp rand_suffix, do: :crypto.strong_rand_bytes(6) |> Base.url_encode64(padding: false)

  defp cleanup(_paths, true), do: :ok
  defp cleanup(paths, false), do: Enum.each(paths, &File.rm/1)
end
