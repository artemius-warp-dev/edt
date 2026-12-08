defmodule EncryptDecryptTool.GitRemote do
  @moduledoc """
  A git repository (e.g. a private GitHub repo) as a place to store an
  encrypted archive, through the system `git` and whatever credentials it
  already has (SSH key, credential helper). Infrastructure only: it moves
  opaque bytes and knows nothing about encryption or archives.

  A push writes the bytes as `edt-part-00000`, `edt-part-00001`, ... (each
  at most 48 MiB, under GitHub's 50 MB warning and 100 MB hard
  limit) in a single parentless commit and force-pushes it to the branch,
  so the remote only ever holds the latest snapshot: encrypted data
  doesn't delta-compress, and keeping every version would grow the repo
  by the full archive size on each push.

  Both directions go through a throwaway bare repo under `Config.cache_dir/0`
  (not `/tmp`, which is often RAM-backed): `git fast-import` builds the
  commit from the stream, and `git cat-file` streams the parts back, so
  memory stays at about one part and no working tree is ever written.
  """

  alias EncryptDecryptTool.Config

  @part_size 48 * 1024 * 1024
  @part_prefix "edt-part-"
  @ref "refs/edt/snapshot"

  @doc """
  Writes `content` (an enumerable of iodata) as the only commit of
  `branch` on `remote`, replacing whatever was there. `opts`:
  `:on_progress` (called with the byte count so far), `:part_size` (bytes
  per part file, default 48 MiB). Returns `{:ok,
  part_count}` or `{:error, reason}`. If anything fails before the final
  `git push`, the remote is untouched.
  """
  def upload(content, remote, branch, opts \\ []) do
    with {:ok, git} <- git_executable() do
      with_scratch_repo(git, fn repo ->
        with {:ok, parts} <- import_snapshot(git, repo, content, opts),
             :ok <-
               git(git, repo, ["push", "--force", remote, "#{@ref}:refs/heads/#{branch}"],
                 progress: true
               ) do
          {:ok, parts}
        end
      end)
    end
  end

  @doc """
  Fetches the latest snapshot of `branch` from `remote` and feeds its bytes,
  in order and as they're read, through `fun.(chunk, acc)`, which returns
  `{:ok, acc}` or `{:error, reason}`. Returns `{:ok, acc}` or
  `{:error, reason, acc}` (same shape as `GoogleDrive.download_stream/4`).
  """
  def download_stream(remote, branch, acc, fun, opts \\ []) do
    result =
      with {:ok, git} <- git_executable() do
        with_scratch_repo(git, fn repo ->
          with :ok <-
                 git(git, repo, ["fetch", "--depth=1", remote, "refs/heads/#{branch}:#{@ref}"],
                   progress: true
                 ),
               {:ok, parts} <- list_parts(git, repo, remote, branch) do
            stream_parts(git, repo, parts, {acc, 0}, fun, opts[:on_progress])
          end
        end)
      end

    case result do
      {:ok, {acc, _bytes}} -> {:ok, acc}
      {:error, reason, {acc, _bytes}} -> {:error, reason, acc}
      {:error, reason} -> {:error, reason, acc}
    end
  end

  # -- push ------------------------------------------------------------------

  defp import_snapshot(git, repo, content, opts) do
    on_progress = opts[:on_progress]
    part_size = opts[:part_size] || @part_size

    port =
      Port.open({:spawn_executable, git}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["fast-import", "--quiet", "--done"],
        cd: repo,
        env: port_env()
      ])

    try do
      {buf, size, parts, total} =
        Enum.reduce(content, {[], 0, 0, 0}, fn data, {buf, size, parts, total} ->
          bytes = IO.iodata_length(data)
          if on_progress, do: on_progress.(total + bytes)
          write_full_parts(port, part_size, [buf, data], size + bytes, parts, total + bytes)
        end)

      parts = if size > 0 or parts == 0, do: write_part(port, buf, size, parts), else: parts
      Port.command(port, commit_command(parts, total))
      await_exit(port, "git fast-import", fn -> {:ok, parts} end)
    rescue
      # The port died under us (fast-import failed); report what it said.
      ArgumentError ->
        await_exit(port, "git fast-import", fn -> {:error, "git fast-import exited early"} end)
    after
      if Port.info(port), do: Port.close(port)
    end
  end

  defp write_full_parts(port, part_size, buf, size, parts, total) when size >= part_size do
    <<part::binary-size(part_size), rest::binary>> = IO.iodata_to_binary(buf)
    parts = write_part(port, part, part_size, parts)
    write_full_parts(port, part_size, rest, size - part_size, parts, total)
  end

  defp write_full_parts(_port, _part_size, buf, size, parts, total),
    do: {buf, size, parts, total}

  defp write_part(port, data, size, index) do
    Port.command(port, ["blob\nmark :#{index + 1}\ndata #{size}\n", data, "\n"])
    index + 1
  end

  defp commit_command(parts, total) do
    message = "edt snapshot (#{parts} part(s), #{total} bytes)\n"
    now = System.os_time(:second)

    files =
      for i <- 0..(parts - 1)//1, do: "M 100644 :#{i + 1} #{part_name(i)}\n"

    [
      "commit #{@ref}\n",
      "committer edt <edt@localhost> #{now} +0000\n",
      "data #{byte_size(message)}\n",
      message,
      files,
      "\ndone\n"
    ]
  end

  defp part_name(i), do: @part_prefix <> String.pad_leading(Integer.to_string(i), 5, "0")

  # -- pull ------------------------------------------------------------------

  defp list_parts(git, repo, remote, branch) do
    case System.cmd(git, ["ls-tree", @ref], cd: repo, env: git_env(), stderr_to_stdout: true) do
      {out, 0} ->
        parts =
          for line <- String.split(out, "\n", trim: true),
              [_mode, "blob", sha, name] <- [String.split(line, ~r/\s+/, parts: 4)],
              String.starts_with?(name, @part_prefix),
              do: {name, sha}

        case Enum.sort(parts) do
          [] -> {:error, "#{remote} (branch #{branch}) holds no edt snapshot"}
          sorted -> {:ok, Enum.map(sorted, &elem(&1, 1))}
        end

      {out, status} ->
        {:error, "git ls-tree failed (exit #{status}): #{String.trim(out)}"}
    end
  end

  defp stream_parts(_git, _repo, [], acc, _fun, _on_progress), do: {:ok, acc}

  defp stream_parts(git, repo, [sha | rest], acc, fun, on_progress) do
    port =
      Port.open({:spawn_executable, git}, [
        :binary,
        :exit_status,
        args: ["cat-file", "blob", sha],
        cd: repo,
        env: port_env()
      ])

    case read_blob(port, acc, fun, on_progress) do
      {:ok, acc} -> stream_parts(git, repo, rest, acc, fun, on_progress)
      error -> error
    end
  end

  defp read_blob(port, {acc, bytes} = state, fun, on_progress) do
    receive do
      {^port, {:data, data}} ->
        case fun.(data, acc) do
          {:ok, acc} ->
            bytes = bytes + byte_size(data)
            if on_progress, do: on_progress.(bytes)
            read_blob(port, {acc, bytes}, fun, on_progress)

          {:error, reason} ->
            Port.close(port)
            {:error, reason, state}
        end

      {^port, {:exit_status, 0}} ->
        {:ok, state}

      {^port, {:exit_status, status}} ->
        {:error, "git cat-file failed (exit #{status})", state}
    end
  end

  # -- plumbing --------------------------------------------------------------

  defp git_executable do
    case System.find_executable("git") do
      nil -> {:error, "git not found on PATH — install git to push to a git remote"}
      git -> {:ok, git}
    end
  end

  defp with_scratch_repo(git, fun) do
    dir = Path.join(Config.cache_dir(), "git-#{System.unique_integer([:positive])}")

    try do
      with :ok <- File.mkdir_p(dir),
           :ok <- git(git, dir, ["init", "--bare", "--quiet"]) do
        fun.(dir)
      else
        {:error, reason} when is_atom(reason) ->
          {:error, "could not create #{dir}: #{:file.format_error(reason)}"}

        error ->
          error
      end
    after
      File.rm_rf(dir)
    end
  end

  # Interactive runs show git's own progress/errors on stderr; background
  # runs capture them into the error message instead (for the journal).
  defp git(git, repo, args, opts \\ []) do
    if opts[:progress] && Config.interactive?() do
      # Start on a clean line, past any progress counter the CLI drew.
      IO.write(:stderr, "\r\e[K")

      {_, status} =
        System.cmd(git, args,
          cd: repo,
          env: git_env(),
          stderr_to_stdout: true,
          into: IO.binstream(:standard_error, 1)
        )

      if status == 0, do: :ok, else: {:error, "git #{hd(args)} failed (exit #{status})"}
    else
      case System.cmd(git, args, cd: repo, env: git_env(), stderr_to_stdout: true) do
        {_, 0} -> :ok
        {out, status} -> {:error, "git #{hd(args)} failed (exit #{status}): #{String.trim(out)}"}
      end
    end
  end

  # Port.open/2 wants charlists where System.cmd/3 takes strings.
  defp port_env, do: for({k, v} <- git_env(), do: {to_charlist(k), to_charlist(v)})

  # Never let a background run hang on a username/password prompt.
  defp git_env do
    if Config.interactive?(), do: [], else: [{"GIT_TERMINAL_PROMPT", "0"}]
  end

  defp await_exit(port, what, on_success) do
    await_exit(port, what, on_success, [])
  end

  defp await_exit(port, what, on_success, output) do
    receive do
      {^port, {:data, data}} ->
        await_exit(port, what, on_success, [output, data])

      {^port, {:exit_status, 0}} ->
        on_success.()

      {^port, {:exit_status, status}} ->
        {:error, "#{what} failed (exit #{status}): #{String.trim(IO.iodata_to_binary(output))}"}
    after
      600_000 -> {:error, "#{what} timed out"}
    end
  end
end
