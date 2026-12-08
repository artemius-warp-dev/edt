defmodule EncryptDecryptTool.GoogleDrive do
  @moduledoc """
  Uploads/downloads files via the Google Drive v3 API.

  Auth is OAuth2's "Desktop app" loopback flow (RFC 8252): `authorize/3`
  opens a raw `:gen_tcp` listener on `127.0.0.1`, prints a consent URL, and
  waits for Google's redirect carrying the authorization code — no
  webserver dependency needed for one request. The resulting refresh token
  is long-lived; each call exchanges it for a short-lived access token.

  File upload/update is a hand-built resumable upload rather than the
  generated `GoogleApi.Drive` client's own call, which is broken on Tesla
  >= 1.18.2 (`google_gax`, unmaintained since 2021, passes an atom where
  Tesla now requires a string for `Content-Disposition`). Sharing
  (`Permissions.drive_permissions_create/3`) sends plain JSON, so it isn't
  affected and still uses the generated client.

  Both directions stream: uploads are sent in `@upload_chunk`-sized pieces
  of a lazily-produced enumerable (total size need not be known up front),
  and downloads hand each received piece to a callback — neither ever holds
  or writes the whole file locally.
  """

  alias EncryptDecryptTool.{Config, DirState}
  alias GoogleApi.Drive.V3.Api.Permissions
  alias GoogleApi.Drive.V3.Connection
  alias GoogleApi.Drive.V3.Model.Permission

  @token_url "https://oauth2.googleapis.com/token"
  @auth_url "https://accounts.google.com/o/oauth2/v2/auth"
  @upload_url "https://www.googleapis.com/upload/drive/v3/files"
  # Least-privilege scope: only files this app itself creates, not the
  # user's whole Drive.
  @scope "https://www.googleapis.com/auth/drive.file"
  # Req's own default receive_timeout (15s) is fine for small JSON calls
  # (auth) but nowhere near enough for the actual file transfer once it's
  # more than a few MB — a slow/loaded connection legitimately needs
  # minutes, not seconds, and the previous lack of an override surfaced as
  # a bare %Req.TransportError{reason: :timeout} on anything but a tiny
  # file. 10 minutes is generous without being effectively unbounded.
  @transfer_opts [receive_timeout: :timer.minutes(10), connect_options: [timeout: 30_000]]
  # Resumable uploads must send chunks in multiples of 256 KiB (except the
  # last); 8 MiB keeps request count low without holding much in memory.
  @upload_chunk 32 * 256 * 1024
  @upload_attempts 5
  @progress_step 1024 * 1024

  @doc "The Drive file ID a `push` of `dir` last wrote to, or `nil`."
  def remembered_file_id(dir), do: DirState.get(dir, :file_id)

  defp target_file_id(opts), do: opts[:file_id] || remembered_file_id(opts[:project_dir])

  defp remember_file_id(dir, file_id), do: DirState.put(dir, file_id: file_id)

  @doc """
  One-time OAuth2 "Desktop app" loopback setup: opens `127.0.0.1:port` (0 =
  random free port), prints the authorization URL, waits for the browser
  redirect, and exchanges the code for a refresh token.
  """
  def authorize(client_id, client_secret, port \\ nil) do
    with {:ok, socket, port} <- listen(port || 0) do
      redirect_uri = "http://127.0.0.1:#{port}"
      state = random_state()
      auth_url = build_auth_url(client_id, redirect_uri, state)

      IO.puts("""

      Open this URL in a browser and approve access:

      #{auth_url}

      Waiting for the browser redirect back to #{redirect_uri} ...
      """)

      open_browser(auth_url)

      result = accept_redirect(socket, state)
      :gen_tcp.close(socket)

      with {:ok, code} <- result do
        exchange_code(client_id, client_secret, code, redirect_uri)
      end
    end
  end

  @doc """
  Runs `authorize/3` and saves the client ID/secret and the new refresh
  token into the user config file. Returns `{:ok, message}` describing
  where it was saved (never the token itself), or `{:error, reason}`.
  """
  def authorize_and_save(client_id, client_secret, opts \\ []) do
    with {:ok, refresh_token} <- authorize(client_id, client_secret, opts[:port]),
         {:ok, path} <-
           Config.put_user_settings(
             google_client_id: client_id,
             google_client_secret: client_secret,
             google_refresh_token: refresh_token
           ) do
      effective = Config.google_drive_settings(opts[:project_dir])

      if effective.refresh_token == refresh_token do
        {:ok, "Authorized — saved the new Google refresh token to #{path}"}
      else
        # An env var or project .edt.exs outranks the user file, so the
        # freshly saved token wouldn't actually be used.
        {:error,
         "saved the new Google refresh token to #{path}, but a different " <>
           "google_refresh_token is set with higher precedence (EDT_GOOGLE_REFRESH_TOKEN env " <>
           "var or a project .edt.exs) — remove it there so the saved one is used"}
      end
    end
  end

  @doc """
  Uploads `source` — a file path, or an enumerable of iodata consumed
  lazily — into `opts[:folder_id]` (or Drive's root) as `opts[:name]`. With
  `opts[:project_dir]`, this upserts: the first call creates a file and
  remembers its ID in `#{DirState.filename()}`; later calls for the same
  directory update that file in place instead of creating a new one. Pass
  `opts[:file_id]` to target a specific existing file instead.

  `opts[:on_progress]`, if given, is called with the number of bytes Drive
  has acknowledged so far, after each chunk.
  """
  def upload_file(source, opts \\ []) do
    with {:ok, token, folder_id, content} <- prepare(source, opts),
         {:ok, %{"id" => id}, _created_or_updated} <-
           upsert_file(token, content, folder_id, opts, fields: "id") do
      {:ok, id}
    end
  end

  @doc """
  Like `upload_file/2`, then grants "anyone with the link can view" — only
  on first creation, not on every update. Returns `{:ok, %{file_id:, link:}}`.
  Sharing openly is safe because the file itself stays opaque ciphertext.
  """
  def upload_and_share(source, opts \\ []) do
    with {:ok, token, folder_id, content} <- prepare(source, opts),
         {:ok, %{"id" => file_id, "webViewLink" => link}, created_or_updated} <-
           upsert_file(token, content, folder_id, opts, fields: "id,webViewLink") do
      case created_or_updated do
        # A fresh file needs sharing; an update to one already shared doesn't
        # (also avoids piling up duplicate "anyone" permissions on every push).
        :created ->
          with {:ok, _permission} <- share_with_anyone(token, file_id) do
            {:ok, %{file_id: file_id, link: link}}
          end

        :updated ->
          {:ok, %{file_id: file_id, link: link}}
      end
    end
  end

  # Shared by upload_file/2 and upload_and_share/2: creates a new file if
  # `opts` has no target ID yet, otherwise updates that ID in place — unless
  # the remembered ID no longer exists on Drive (deleted, e.g. emptied from
  # trash), in which case it falls back to creating a fresh one rather than
  # failing outright, and remembers the new ID from then on. The 404 shows
  # up when opening the upload session, before `content` is consumed, so the
  # fallback can still send it.
  defp upsert_file(token, content, folder_id, opts, extra_params) do
    fields = Keyword.get(extra_params, :fields, "id")
    name = opts[:name]

    created =
      fn ->
        with {:ok, session} <- create_session(token, name, folder_id, fields),
             {:ok, resp} <- send_content(token, session, content, opts[:on_progress]) do
          remember_file_id(opts[:project_dir], resp["id"])
          {:ok, resp, :created}
        end
      end

    case target_file_id(opts) do
      nil ->
        created.()

      id ->
        case update_session(token, id, name, fields) do
          {:ok, session} ->
            with {:ok, resp} <- send_content(token, session, content, opts[:on_progress]) do
              remember_file_id(opts[:project_dir], resp["id"])
              {:ok, resp, :updated}
            end

          {:error, {:not_found, _reason}} ->
            created.()

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc """
  Streams Drive file `file_id`'s content through `fun`, without buffering
  it: `fun.(chunk, acc)` is called for each received piece and returns
  `{:ok, acc}` to continue or `{:error, reason}` to stop. Returns
  `{:ok, acc}`, or `{:error, reason, last_acc}` so the caller can clean up
  whatever state it had built when the transfer or `fun` fails.

  `opts[:on_progress]`, if given, is called with the bytes received so far,
  roughly every MiB.
  """
  def download_stream(file_id, acc, fun, opts \\ []) do
    with {:ok, token} <- get_access_token(opts) do
      # Req runs `into:` in this process, so the latest acc is kept in the
      # process dictionary — that way it survives a transport error, which
      # comes back without the response it would otherwise live in.
      key = {__MODULE__, :download, make_ref()}
      Process.put(key, {:ok, acc})

      try do
        file_id |> request_download(token, key, fun, opts[:on_progress]) |> download_result(key)
      after
        Process.delete(key)
      end
    else
      {:error, reason} -> {:error, reason, acc}
    end
  end

  defp request_download(file_id, token, key, fun, on_progress) do
    url = "https://www.googleapis.com/drive/v3/files/#{file_id}?alt=media"

    into = fn {:data, data}, {req, resp} ->
      if resp.status in 200..299 do
        {:ok, acc} = Process.get(key)
        received = Req.Response.get_private(resp, :received, 0) + byte_size(data)
        report_progress(on_progress, received - byte_size(data), received)

        case fun.(data, acc) do
          {:ok, acc} ->
            Process.put(key, {:ok, acc})
            {:cont, {req, Req.Response.put_private(resp, :received, received)}}

          {:error, reason} ->
            Process.put(key, {:error, reason, acc})
            {:halt, {req, resp}}
        end
      else
        {:cont, {req, %{resp | body: resp.body <> data}}}
      end
    end

    # No transparent retries or decompression: a retry would replay bytes
    # `fun` already consumed, and the stream must reach `fun` as stored.
    Req.get(
      url,
      [
        headers: [{"authorization", "Bearer #{token}"}],
        into: into,
        retry: false,
        compressed: false
      ] ++ @transfer_opts
    )
  end

  defp download_result(response, key) do
    state = Process.get(key)
    acc = elem(state, tuple_size(state) - 1)

    case {response, state} do
      {{:ok, %{status: status}}, {:ok, acc}} when status in 200..299 ->
        {:ok, acc}

      {{:ok, %{status: status}}, {:error, reason, acc}} when status in 200..299 ->
        {:error, reason, acc}

      {{:ok, %{status: status, body: body}}, _state} ->
        {:error, "Google Drive download failed (#{status}): #{inspect(body)}", acc}

      {{:error, reason}, _state} ->
        {:error, "Google Drive download failed: #{inspect(reason)}", acc}
    end
  end

  defp report_progress(on_progress, before, now) do
    if div(before, @progress_step) != div(now, @progress_step), do: notify(on_progress, now)
    :ok
  end

  defp notify(nil, _bytes), do: :ok
  defp notify(on_progress, bytes), do: on_progress.(bytes)

  @doc """
  Finds a Drive file by its exact (case-sensitive) name — or any of a list
  of names — among files this app can see. Errors on no match or more than one — Drive allows
  duplicate names, so a match isn't guaranteed unique.
  """
  def find_file_by_name(names, opts \\ []) do
    names = List.wrap(names)
    name = Enum.map_join(names, " or ", &inspect/1)

    with {:ok, token} <- get_access_token(opts) do
      by_name = Enum.map_join(names, " or ", &"name = '#{escape_query(&1)}'")
      query = "(#{by_name}) and trashed = false"

      url =
        "https://www.googleapis.com/drive/v3/files?" <>
          URI.encode_query(%{"q" => query, "fields" => "files(id,name)"})

      case Req.get(url, [headers: [{"authorization", "Bearer #{token}"}]] ++ @transfer_opts) do
        {:ok, %{status: status, body: %{"files" => []}}} when status in 200..299 ->
          {:error,
           "no Google Drive file named #{name} found among files this app can " <>
             "see — check the name (it's whatever `push` printed/named it, usually " <>
             "<project-dir-name>.tar.gz.enc), or use --file-id instead"}

        {:ok, %{status: status, body: %{"files" => [%{"id" => id}]}}} when status in 200..299 ->
          {:ok, id}

        {:ok, %{status: status, body: %{"files" => files}}} when status in 200..299 ->
          ids = files |> Enum.map(& &1["id"]) |> Enum.join(", ")

          {:error,
           "#{length(files)} Google Drive files named #{name} found — ambiguous, " <>
             "use --file-id to pick one: #{ids}"}

        {:ok, %{status: status, body: body}} ->
          {:error, "Google Drive search failed (#{status}): #{inspect(body)}"}

        {:error, reason} ->
          {:error, "Google Drive search failed: #{inspect(reason)}"}
      end
    end
  end

  defp escape_query(str) do
    str
    |> String.replace("\\", "\\\\")
    |> String.replace("'", "\\'")
  end

  defp prepare(source, opts) do
    with {:ok, content} <- content(source),
         {:ok, token} <- get_access_token(opts) do
      folder_id = opts[:folder_id] || Config.google_drive_settings(opts[:project_dir]).folder_id
      {:ok, token, folder_id, content}
    end
  end

  defp content(path) when is_binary(path) do
    with :ok <- ensure_file_exists(path), do: {:ok, File.stream!(path, @upload_chunk)}
  end

  defp content(enumerable), do: {:ok, enumerable}

  @doc """
  Checks the saved Google credentials work by fetching an access token —
  re-authorizing interactively if the refresh token has expired. `push`
  calls this before packing so an auth problem surfaces up front, not after
  minutes of zipping and encrypting.
  """
  def ensure_authorized(opts \\ []) do
    with {:ok, _token} <- get_access_token(opts), do: :ok
  end

  defp get_access_token(opts) do
    settings = Config.google_drive_settings(opts[:project_dir])

    with :ok <- validate(settings) do
      case refresh_access_token(
             settings.client_id,
             settings.client_secret,
             settings.refresh_token
           ) do
        {:error, :invalid_grant} -> reauthorize(settings, opts, Config.interactive?())
        result -> result
      end
    end
  end

  defp reauthorize(_settings, _opts, false = _interactive?) do
    {:error,
     "Google Drive authorization has expired or was revoked — run `edt drive-auth` " <>
       "interactively to renew it (a background run can't open a browser)"}
  end

  # The refresh token was revoked or expired (7 days for a consent screen in
  # Testing status). Walk the user through the browser flow again, save the
  # new token, and carry on with the original command.
  defp reauthorize(settings, opts, true = _interactive?) do
    IO.puts(
      :stderr,
      "Google Drive authorization has expired or was revoked — re-authorizing. If this " <>
        "happens every ~7 days, publish your OAuth consent screen (see README)."
    )

    with {:ok, msg} <-
           authorize_and_save(settings.client_id, settings.client_secret,
             project_dir: opts[:project_dir]
           ) do
      IO.puts(:stderr, msg)
      settings = Config.google_drive_settings(opts[:project_dir])

      case refresh_access_token(
             settings.client_id,
             settings.client_secret,
             settings.refresh_token
           ) do
        {:error, :invalid_grant} -> {:error, "Google rejected the freshly issued refresh token"}
        result -> result
      end
    end
  end

  # Best effort: the URL is printed anyway, so a headless box (no
  # xdg-open/open, or no display over SSH) just falls back to copy-paste.
  defp open_browser(url) do
    opener = Enum.find(["xdg-open", "open"], &System.find_executable/1)

    if opener do
      Task.start(fn -> System.cmd(opener, [url], stderr_to_stdout: true) end)
    end

    :ok
  end

  # Opens a resumable upload session for a new file; the returned session
  # URI is where the content then goes, chunk by chunk.
  defp create_session(token, name, folder_id, fields) do
    url = @upload_url <> "?uploadType=resumable&fields=" <> URI.encode_www_form(fields)
    start_session(:post, url, token, metadata_map(name, folder_id), "upload")
  end

  # Sends metadata (just the name — not `parents`, since moving an existing
  # file between folders needs the addParents/removeParents query params,
  # not the request body) alongside the content on every update, not just
  # content-only, so a rename (e.g. a fixed-up `name:` after the fact)
  # takes effect on the next push instead of being stuck forever.
  defp update_session(token, file_id, name, fields) do
    url =
      @upload_url <>
        "/#{file_id}?uploadType=resumable&fields=" <> URI.encode_www_form(fields)

    start_session(:patch, url, token, %{name: name}, "update")
  end

  defp start_session(method, url, token, metadata, action) do
    headers = [
      {"authorization", "Bearer #{token}"},
      {"x-upload-content-type", "application/octet-stream"}
    ]

    case Req.request(
           [method: method, url: url, headers: headers, json: metadata] ++ @transfer_opts
         ) do
      {:ok, %{status: status} = resp} when status in 200..299 ->
        case Req.Response.get_header(resp, "location") do
          [session | _] -> {:ok, session}
          [] -> {:error, "Google Drive #{action} failed: no upload session URI returned"}
        end

      {:ok, %{status: 404, body: body}} ->
        {:error, {:not_found, "Google Drive #{action} failed (404): #{inspect(body)}"}}

      {:ok, %{status: status, body: body}} ->
        {:error, "Google Drive #{action} failed (#{status}): #{inspect(body)}"}

      {:error, reason} ->
        {:error, "Google Drive #{action} failed: #{inspect(reason)}"}
    end
  end

  # Re-chunks `content` into @upload_chunk pieces. A piece is only sent
  # once more data is known to follow it, so the last one can carry the
  # total size Drive needs to finalize the file.
  defp send_content(token, session, content, on_progress) do
    upload = %{token: token, session: session, on_progress: on_progress}

    result =
      Enum.reduce_while(content, {:ok, 0, <<>>}, fn data, {:ok, offset, buf} ->
        case send_full_chunks(upload, offset, buf <> IO.iodata_to_binary(data)) do
          {:ok, offset, buf} -> {:cont, {:ok, offset, buf}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    with {:ok, offset, buf} <- result do
      put_chunk(upload, buf, offset, offset + byte_size(buf), 1)
    end
  end

  defp send_full_chunks(upload, offset, buf) when byte_size(buf) > @upload_chunk do
    <<chunk::binary-size(@upload_chunk), rest::binary>> = buf

    with {:ok, :incomplete} <- put_chunk(upload, chunk, offset, nil, 1) do
      send_full_chunks(upload, offset + @upload_chunk, rest)
    end
  end

  defp send_full_chunks(_upload, offset, buf), do: {:ok, offset, buf}

  # Sends `chunk` (starting at byte `offset`) to the session. `total` is nil
  # for intermediate chunks. Drive may persist only part of a chunk (it
  # reports how much in the Range header), and a dropped connection or 5xx
  # leaves it unclear what arrived — both are resolved by asking the session
  # how far it got and resending the rest.
  defp put_chunk(upload, chunk, offset, total, attempt) do
    last = offset + byte_size(chunk) - 1
    range = if byte_size(chunk) == 0, do: "*", else: "#{offset}-#{last}"

    case session_put(upload, chunk, "bytes #{range}/#{total || "*"}") do
      {:ok, %{status: status, body: body}} when status in 200..201 and total != nil ->
        notify(upload.on_progress, total)
        {:ok, body}

      {:ok, %{status: 308} = resp} ->
        resend_rest(upload, chunk, offset, total, committed(resp), attempt)

      {:ok, %{status: 404}} ->
        {:error, "Google Drive upload session expired — run the push again"}

      {:ok, %{status: status} = resp} when status >= 500 or status == 429 ->
        retry_chunk(upload, chunk, offset, total, attempt, "(#{status}): #{inspect(resp.body)}")

      {:ok, %{status: status, body: body}} ->
        {:error, "Google Drive upload failed (#{status}): #{inspect(body)}"}

      {:error, reason} ->
        retry_chunk(upload, chunk, offset, total, attempt, inspect(reason))
    end
  end

  defp resend_rest(upload, chunk, offset, total, committed, attempt) do
    sent = committed - offset

    cond do
      sent >= byte_size(chunk) and total == nil ->
        notify(upload.on_progress, committed)
        {:ok, :incomplete}

      sent >= 0 and sent <= byte_size(chunk) ->
        rest = binary_part(chunk, sent, byte_size(chunk) - sent)
        put_chunk(upload, rest, committed, total, attempt)

      true ->
        {:error, "Google Drive upload went out of sync (server has #{committed} bytes)"}
    end
  end

  defp retry_chunk(_upload, _chunk, _offset, _total, attempt, detail)
       when attempt >= @upload_attempts do
    {:error, "Google Drive upload failed after #{attempt} attempts: #{detail}"}
  end

  defp retry_chunk(upload, chunk, offset, total, attempt, _detail) do
    Process.sleep(1000 * 2 ** (attempt - 1))

    # Ask the session what it has before resending.
    case session_put(upload, <<>>, "bytes */#{total || "*"}") do
      {:ok, %{status: status, body: body}} when status in 200..201 and total != nil ->
        {:ok, body}

      {:ok, %{status: 308} = resp} ->
        resend_rest(upload, chunk, offset, total, committed(resp), attempt + 1)

      _ ->
        put_chunk(upload, chunk, offset, total, attempt + 1)
    end
  end

  # `redirect: false` because Drive answers intermediate chunks with
  # "308 Resume Incomplete", which Req would otherwise try to follow.
  defp session_put(upload, chunk, content_range) do
    headers = [
      {"authorization", "Bearer #{upload.token}"},
      {"content-range", content_range}
    ]

    Req.put(
      upload.session,
      [headers: headers, body: chunk, redirect: false, retry: false] ++ @transfer_opts
    )
  end

  # "Range: bytes=0-N" means bytes 0..N are persisted; no header means none.
  defp committed(resp) do
    with ["bytes=" <> range | _] <- Req.Response.get_header(resp, "range"),
         [_, last] <- String.split(range, "-"),
         {last, ""} <- Integer.parse(last) do
      last + 1
    else
      _ -> 0
    end
  end

  defp metadata_map(name, folder_id) do
    case parents(folder_id) do
      nil -> %{name: name}
      list -> %{name: name, parents: list}
    end
  end

  defp share_with_anyone(token, file_id) do
    connection = Connection.new(token)

    case Permissions.drive_permissions_create(connection, file_id,
           body: %Permission{type: "anyone", role: "reader"}
         ) do
      {:ok, %Permission{}} ->
        {:ok, :shared}

      {:error, reason} ->
        {:error, "could not make the Drive file link-shareable: #{inspect(reason)}"}
    end
  end

  defp parents(nil), do: nil
  defp parents(""), do: nil
  defp parents(folder_id), do: [folder_id]

  defp listen(port) do
    opts = [:binary, packet: :raw, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]

    case :gen_tcp.listen(port, opts) do
      {:ok, socket} ->
        {:ok, actual_port} = :inet.port(socket)
        {:ok, socket, actual_port}

      {:error, reason} ->
        {:error, "could not open local port #{port} for the OAuth redirect: #{inspect(reason)}"}
    end
  end

  defp build_auth_url(client_id, redirect_uri, state) do
    query =
      URI.encode_query(%{
        "client_id" => client_id,
        "redirect_uri" => redirect_uri,
        "response_type" => "code",
        "scope" => @scope,
        # "offline" + forced re-consent so Google issues a refresh token
        # even if this client was already authorized before.
        "access_type" => "offline",
        "prompt" => "consent",
        "state" => state
      })

    "#{@auth_url}?#{query}"
  end

  defp accept_redirect(socket, expected_state) do
    with {:ok, client} <- :gen_tcp.accept(socket, 180_000),
         {:ok, request} <- :gen_tcp.recv(client, 0, 10_000) do
      result = parse_callback(request, expected_state)
      :gen_tcp.send(client, callback_response(result))
      :gen_tcp.close(client)
      result
    else
      {:error, :timeout} -> {:error, "timed out waiting for the browser to approve access"}
      {:error, reason} -> {:error, "OAuth redirect failed: #{inspect(reason)}"}
    end
  end

  defp parse_callback(request, expected_state) do
    with [_, path] <- Regex.run(~r{^GET (\S+) HTTP/}, request),
         %URI{query: query} when is_binary(query) <- URI.parse(path) do
      params = URI.decode_query(query)

      cond do
        params["error"] -> {:error, "authorization was denied: #{params["error"]}"}
        params["state"] != expected_state -> {:error, "OAuth state mismatch — aborting"}
        code = params["code"] -> {:ok, code}
        true -> {:error, "no authorization code in the browser redirect"}
      end
    else
      _ -> {:error, "could not parse the browser redirect"}
    end
  end

  defp callback_response({:ok, _code}) do
    http_response("Authorized — you can close this tab and return to the terminal.")
  end

  defp callback_response({:error, reason}) do
    http_response("Authorization failed: #{reason}")
  end

  defp http_response(message) do
    body = "<html><body><p>#{message}</p></body></html>"

    "HTTP/1.1 200 OK\r\n" <>
      "Content-Type: text/html\r\n" <>
      "Content-Length: #{byte_size(body)}\r\n" <>
      "Connection: close\r\n\r\n" <>
      body
  end

  defp random_state, do: :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)

  defp exchange_code(client_id, client_secret, code, redirect_uri) do
    request = [
      client_id: client_id,
      client_secret: client_secret,
      code: code,
      grant_type: "authorization_code",
      redirect_uri: redirect_uri
    ]

    case Req.post(@token_url, form: request) do
      {:ok, %{body: %{"refresh_token" => refresh_token}}} ->
        {:ok, refresh_token}

      {:ok, %{body: %{"access_token" => _}}} ->
        {:error,
         "Google approved access but did not return a refresh token (it only issues one on " <>
           "first consent). Revoke this app at https://myaccount.google.com/permissions and " <>
           "run `edt drive-auth` again."}

      {:ok, %{status: status, body: body}} ->
        {:error, "token exchange failed (#{status}): #{inspect(body)}"}

      {:error, reason} ->
        {:error, "token exchange failed: #{inspect(reason)}"}
    end
  end

  defp refresh_access_token(client_id, client_secret, refresh_token) do
    request = [
      client_id: client_id,
      client_secret: client_secret,
      refresh_token: refresh_token,
      grant_type: "refresh_token"
    ]

    case Req.post(@token_url, form: request) do
      {:ok, %{body: %{"access_token" => token}}} ->
        {:ok, token}

      # Google returns this when the refresh token is expired or revoked —
      # most often because the OAuth consent screen is in "Testing" status,
      # where refresh tokens expire after 7 days.
      {:ok, %{status: 400, body: %{"error" => "invalid_grant"}}} ->
        {:error, :invalid_grant}

      {:ok, %{status: status, body: body}} ->
        {:error, "could not refresh Google access token (#{status}): #{inspect(body)}"}

      {:error, reason} ->
        {:error, "could not refresh Google access token: #{inspect(reason)}"}
    end
  end

  defp ensure_file_exists(path) do
    if File.regular?(path), do: :ok, else: {:error, "not a file: #{path}"}
  end

  defp validate(%{client_id: id, client_secret: secret, refresh_token: token}) do
    missing =
      [client_id: id, client_secret: secret, refresh_token: token]
      |> Enum.filter(fn {_k, v} -> is_nil(v) or v == "" end)
      |> Enum.map(&elem(&1, 0))

    if missing == [] do
      :ok
    else
      {:error,
       "missing Google Drive config: #{Enum.join(missing, ", ")}. Run `edt drive-auth " <>
         "--client-id ID --client-secret SECRET` once (see README) — it saves everything " <>
         "to the user config file."}
    end
  end
end
