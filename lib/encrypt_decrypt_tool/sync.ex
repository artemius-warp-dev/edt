defmodule EncryptDecryptTool.Sync do
  @moduledoc """
  Push/pull use cases: pack + encrypt + upload to Google Drive (optionally
  emailing a share link) or to a git remote such as a private GitHub repo,
  and the reverse. Kept separate from `CLI` so the
  orchestration logic doesn't depend on argument parsing or console I/O.
  """

  alias EncryptDecryptTool.{Archive, Config, Crypto, Delivery, DirState, GitRemote, GoogleDrive}

  @default_branch "main"

  @doc """
  Packs, encrypts, and uploads `dir` to Google Drive as one stream — the
  archive is never written locally or held in memory whole. Returns
  `{:ok, message}` or `{:error, reason}`. If anything fails midway the
  resumable upload is never finalized, so an existing Drive file is left
  as it was.

  With `opts[:if_changed]`, skips the whole push (no network at all) when
  `dir` looks the same as at its last successful push — see
  `Archive.fingerprint/2`. Every successful push records that fingerprint.
  """
  def push(dir, opts) do
    # The state file is per-machine and rewritten by every push, so packing
    # it would also make --if-changed see a change every time.
    exclude = Config.exclude_patterns(dir) ++ [DirState.filename()]
    target = target(dir, opts)
    key = fingerprint_key(target)

    with :ok <- check_push_opts(target, opts),
         {:ok, fingerprint} <- Archive.fingerprint(dir, exclude) do
      if opts[:if_changed] && DirState.get(dir, key) == fingerprint do
        {:ok, "#{dir} unchanged since the last push — skipped"}
      else
        with {:ok, msg} <- push_archive(target, dir, exclude, opts) do
          DirState.put(dir, [{key, fingerprint} | remember(target)])
          {:ok, msg}
        end
      end
    end
  end

  @doc """
  Where `push`/`pull` of `dir` go: `{:git, remote, branch}` when a git
  remote is given (`opts[:git]`), configured (`git_remote`), or remembered
  from an earlier git push/pull of `dir`; otherwise `:drive`.
  `opts[:drive]` forces Drive.
  """
  def target(dir, opts \\ []) do
    remembered = DirState.get(dir, :git_remote)
    remote = opts[:git] || Config.git_remote(dir) || remembered

    cond do
      opts[:drive] || is_nil(remote) ->
        :drive

      true ->
        # A remembered branch only belongs to the remembered remote.
        remembered_branch = if remote == remembered, do: DirState.get(dir, :git_branch)
        branch = opts[:branch] || Config.git_branch(dir) || remembered_branch || @default_branch
        {:git, remote, branch}
    end
  end

  defp fingerprint_key(:drive), do: :fingerprint
  defp fingerprint_key({:git, _, _}), do: :git_fingerprint

  defp remember(:drive), do: []
  defp remember({:git, remote, branch}), do: [git_remote: remote, git_branch: branch]

  defp check_push_opts({:git, _, _}, opts) do
    if opts[:to] || opts[:folder] || opts[:file_id],
      do: {:error, "--to, --folder and --file-id only apply to Google Drive pushes"},
      else: :ok
  end

  defp check_push_opts(:drive, _opts), do: :ok

  defp push_archive({:git, remote, branch}, dir, exclude, opts) do
    with {:ok, archive} <- Archive.stream(dir, exclude) do
      result =
        archive
        |> Crypto.encrypt_stream(opts[:password], Config.kdf_iterations(dir))
        |> GitRemote.upload(remote, branch,
          on_progress: opts[:on_progress],
          part_size: opts[:part_size]
        )

      with {:ok, parts} <- result do
        {:ok,
         "packed, encrypted and pushed #{dir} -> #{remote} (branch #{branch}, " <>
           "#{parts} part(s)). Pull it elsewhere with: edt pull DIR --git #{remote}" <>
           if(branch == @default_branch, do: "", else: " --branch #{branch}")}
      end
    end
  rescue
    e in [File.Error, Archive.Error] -> {:error, Exception.message(e)}
  end

  defp push_archive(:drive, dir, exclude, opts) do
    to = opts[:to] || Config.default_to(dir)
    name = default_archive_name(dir) <> ".enc"

    drive_opts = [
      folder_id: opts[:folder],
      project_dir: dir,
      file_id: opts[:file_id],
      name: name,
      on_progress: opts[:on_progress]
    ]

    with :ok <- GoogleDrive.ensure_authorized(project_dir: dir),
         {:ok, archive} <- Archive.stream(dir, exclude) do
      archive
      |> Crypto.encrypt_stream(opts[:password], Config.kdf_iterations(dir))
      |> upload(dir, name, drive_opts, to, opts[:subject])
    end
  rescue
    e in [File.Error, Archive.Error] -> {:error, Exception.message(e)}
  end

  @doc """
  Streams a Drive file into `dir`: downloads, decrypts, and unpacks it as
  the bytes arrive, with no local copy of the archive. The file is found
  via `opts[:file_id]`, else `dir`'s remembered `.edt-drive.exs`, else
  `opts[:name]`. Returns `{:ok, message}` or `{:error, reason}`.

  Each file lands only once it's fully written and its bytes authenticated,
  but a stream cut off midway (or tampered with) can still leave the
  earlier files of the archive already restored.
  """
  def pull(dir, opts) do
    case target(dir, opts) do
      :drive -> pull_drive(dir, opts)
      git -> pull_git(git, dir, opts)
    end
  end

  defp pull_drive(dir, opts) do
    with {:ok, file_id} <- resolve_file_id(opts, dir) do
      download_opts = [project_dir: dir, on_progress: opts[:on_progress]]

      file_id
      |> GoogleDrive.download_stream(restorer(dir, opts), &restore_chunk/2, download_opts)
      |> finish_download(dir)
    end
  end

  defp pull_git({:git, remote, branch} = target, dir, opts) do
    result =
      remote
      |> GitRemote.download_stream(branch, restorer(dir, opts), &restore_chunk/2,
        on_progress: opts[:on_progress]
      )
      |> finish_download(dir)

    with {:ok, msg} <- result do
      DirState.put(dir, remember(target))
      {:ok, msg <> " from #{remote} (branch #{branch})"}
    end
  end

  defp restorer(dir, opts) do
    {Crypto.decryptor(opts[:password], Config.kdf_iterations(dir)), Archive.unpacker(dir)}
  end

  defp finish_download({:ok, restore}, dir), do: finish_restore(restore, dir)

  defp finish_download({:error, reason, {_dec, unpacker}}, _dir) do
    Archive.abort(unpacker)
    {:error, reason}
  end

  defp restore_chunk(data, {dec, unpacker}) do
    with {:ok, plaintext, dec} <- Crypto.decrypt_update(dec, data),
         {:ok, unpacker} <- Archive.feed(unpacker, plaintext) do
      {:ok, {dec, unpacker}}
    end
  end

  defp finish_restore({dec, unpacker}, dir) do
    with {:ok, plaintext} <- Crypto.decrypt_final(dec),
         {:ok, unpacker} <- Archive.feed(unpacker, plaintext) do
      with {:ok, files} <- Archive.finish(unpacker) do
        {:ok, "pulled, decrypted and unpacked -> #{dir}/ (#{length(files)} file(s))"}
      end
    else
      {:error, reason} ->
        Archive.abort(unpacker)
        {:error, reason}
    end
  end

  @doc "The local `pack` command's default zip filename for a directory: `<basename>.zip`."
  def default_zip_name(dir), do: Path.basename(Path.expand(dir)) <> ".zip"

  @doc "The archive name `push` gives a directory: `<basename>.tar.gz` (`.enc` added on Drive)."
  def default_archive_name(dir), do: Path.basename(Path.expand(dir)) <> ".tar.gz"

  defp upload(content, dir, name, drive_opts, nil, _subject) do
    with {:ok, _file_id} <- GoogleDrive.upload_file(content, drive_opts) do
      {:ok,
       "packed, encrypted and pushed #{dir} -> Google Drive as #{inspect(name)}. " <>
         "Pull it elsewhere with: edt pull DIR --name #{name}"}
    end
  end

  defp upload(content, dir, name, drive_opts, to, subject) do
    subject = subject || Config.default_subject(dir)

    with {:ok, %{link: link}} <- GoogleDrive.upload_and_share(content, drive_opts),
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
        GoogleDrive.find_file_by_name(drive_name_candidates(opts[:name]), project_dir: dir)

      true ->
        {:error, no_file_id_error(dir)}
    end
  end

  defp no_file_id_error(dir) do
    "no Google Drive file linked to #{dir} yet. Either run `edt push #{dir}` first, " <>
      "or if the file already exists on Drive (pushed from elsewhere), point at it by " <>
      "name: --name #{default_archive_name(dir)}.enc (or whatever `push` printed there)"
  end

  # A bare name ("proj") matches what `push` names it now ("proj.tar.gz.enc")
  # or did before streaming ("proj.zip.enc"); a full name is taken as is.
  defp drive_name_candidates(name) do
    if String.ends_with?(name, ".enc"),
      do: [name],
      else: [name <> ".tar.gz.enc", name <> ".zip.enc"]
  end
end
