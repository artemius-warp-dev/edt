defmodule EncryptDecryptTool.GoogleDrive do
  @moduledoc """
  Uploads a file directly to Google Drive via the official generated API
  client (`GoogleApi.Drive`, a `:git` dependency pinned to a specific commit
  of https://github.com/googleapis/elixir-google-api — not on hex under a
  version we've pinned to yet). No `rclone` install/config needed.

  `GoogleApi.Drive` only executes already-authenticated requests; it has no
  opinion on how you get a token. Auth here is OAuth2's standard "Desktop
  app" flow (the loopback IP redirect from RFC 8252): `edt drive-auth`
  starts a one-shot HTTP listener on `127.0.0.1`, prints an
  `accounts.google.com` URL to open, and waits for Google to redirect the
  browser back to that local port with an authorization code — no `plug`/
  `cowboy`/`bandit` dependency needed for a single request, just a raw
  `:gen_tcp` listener. That code is exchanged for a refresh token. The
  resulting refresh token is long-lived (until revoked) and gets exchanged
  for a short-lived access token on every upload — see README for the
  one-time Google Cloud Console setup this still requires.

  This needs a browser that can reach `127.0.0.1` on the machine running
  `edt` — fine locally, and fine over SSH with `-L PORT:localhost:PORT`
  (pass `--port` to pin one), but unlike a device-code flow it can't be
  approved from a *different*, browser-less device.

  The actual file upload does NOT go through the generated client's
  `Files.drive_files_create_iodata/5` — that call is broken with any Tesla
  release from 1.18.2 on. `google_gax` (last published 2021, its GitHub
  repo has no tags to track for a fix) builds the multipart body via
  `Tesla.Multipart.add_field(body, :metadata, ...)`, passing an *atom*
  field name; Tesla 1.18.2 added strict `Content-Disposition` validation
  (fixing CVE-2026-48598, multipart part smuggling) that requires a
  binary and raises `FunctionClauseError` on anything else. There's no
  newer `google_gax` to pin instead, and downgrading Tesla below 1.18.2
  would reintroduce that CVE for every Tesla user in the app, not just
  this one call — not a trade worth making. So `create_file/4` below
  builds the Drive v3 multipart-upload request by hand instead (a `POST
  .../upload/drive/v3/files?uploadType=multipart` with a raw
  `multipart/related` body — two parts, JSON metadata then file bytes,
  per Drive's own docs), the same way `authorize/3` already hand-rolls the
  OAuth2 calls. `Permissions.drive_permissions_create/3` still goes
  through the generated client for sharing — that one sends a plain JSON
  body, not multipart, so it isn't affected.
  """

  alias EncryptDecryptTool.Config
  alias GoogleApi.Drive.V3.Api.Permissions
  alias GoogleApi.Drive.V3.Connection
  alias GoogleApi.Drive.V3.Model.Permission

  @token_url "https://oauth2.googleapis.com/token"
  @auth_url "https://accounts.google.com/o/oauth2/v2/auth"
  @upload_url "https://www.googleapis.com/upload/drive/v3/files"
  # Least-privilege scope: only files this app itself creates, not the
  # user's whole Drive.
  @scope "https://www.googleapis.com/auth/drive.file"
  # Auto-managed, per-directory — not meant to be hand-edited like .edt.exs.
  # Records which Drive file a directory's `push` upserts into, and what
  # `pull` falls back to without --file-id.
  @state_filename ".edt-drive.exs"
  # Req's own default receive_timeout (15s) is fine for small JSON calls
  # (auth) but nowhere near enough for the actual file transfer once it's
  # more than a few MB — a slow/loaded connection legitimately needs
  # minutes, not seconds, and the previous lack of an override surfaced as
  # a bare %Req.TransportError{reason: :timeout} on anything but a tiny
  # file. 10 minutes is generous without being effectively unbounded.
  @transfer_opts [receive_timeout: :timer.minutes(10), connect_options: [timeout: 30_000]]

  @doc """
  The Drive file ID `upload_file/2`/`upload_and_share/2` last wrote for
  `dir` (via `#{@state_filename}` inside it), or `nil` if `dir` has never
  been pushed to (or is `nil`, or that file was removed). Used by `pull`
  to find the right file without being told the ID again.
  """
  def remembered_file_id(nil), do: nil

  def remembered_file_id(dir) do
    path = Path.join(dir, @state_filename)

    if File.exists?(path) do
      case Code.eval_file(path) do
        {%{file_id: id}, _bindings} -> id
        _ -> nil
      end
    end
  rescue
    _ -> nil
  end

  defp target_file_id(opts), do: opts[:file_id] || remembered_file_id(opts[:project_dir])

  defp remember_file_id(nil, _file_id), do: :ok

  defp remember_file_id(dir, file_id) do
    path = Path.join(dir, @state_filename)
    File.write(path, "%{file_id: #{inspect(file_id)}}\n")
  end

  @doc """
  Runs the OAuth2 "Desktop app" loopback flow for a one-time setup: opens a
  local listener on `127.0.0.1` (pass `port` to pin one, e.g. for an SSH
  tunnel — otherwise the OS picks a free one), prints the Google
  authorization URL to visit, and waits for the browser redirect carrying
  the authorization code. Exchanges that for a refresh token. Returns
  `{:ok, refresh_token}` — to be saved into config — or `{:error, reason}`.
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

      result = accept_redirect(socket, state)
      :gen_tcp.close(socket)

      with {:ok, code} <- result do
        exchange_code(client_id, client_secret, code, redirect_uri)
      end
    end
  end

  @doc """
  Uploads `path` into `opts[:folder_id]` (or Drive's config `folder_id`, or
  Drive's own root "My Drive" if neither is set), keeping its basename.
  Returns `{:ok, file_id}` or `{:error, reason}`.

  When `opts[:project_dir]` is given (as `push` does), this is an
  *upsert*, not always a fresh upload: the first call creates a new Drive
  file and remembers its ID in `#{@state_filename}` inside that directory;
  every later call for the same directory finds that ID and updates the
  same file's content in place instead of creating another one — the
  Drive counterpart to `git push`ing to an already-known remote. Pass
  `opts[:file_id]` to point at (and start remembering) a specific existing
  file instead — e.g. one a teammate already created and shared with you.

  Loads the whole file into memory for a single multipart request — fine
  for the multi-hundred-MB archives this is meant to replace Gmail's
  ~25MB attachment cap for, but there's no chunked/resumable upload for
  multi-GB archives yet (Drive supports it; this doesn't implement it).
  """
  def upload_file(path, opts \\ []) do
    with {:ok, token, folder_id} <- prepare(path, opts),
         {:ok, %{"id" => id}, _created_or_updated} <-
           upsert_file(token, path, folder_id, opts, fields: "id") do
      {:ok, id}
    end
  end

  @doc """
  Uploads `path` (same rules as `upload_file/2`, including the
  directory-based upsert behavior) then, only the first time (a fresh
  file doesn't need re-sharing on every update), grants "anyone with the
  link can view" access to it. Returns `{:ok, %{file_id: file_id, link:
  link}}` or `{:error, reason}`.

  Sharing this openly (rather than to one specific Google account) is only
  reasonable because the file itself stays opaque ciphertext — the real
  protection is still the encryption password, not who can reach the link.
  """
  def upload_and_share(path, opts \\ []) do
    with {:ok, token, folder_id} <- prepare(path, opts),
         {:ok, %{"id" => file_id, "webViewLink" => link}, created_or_updated} <-
           upsert_file(token, path, folder_id, opts, fields: "id,webViewLink") do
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
  # failing outright, and remembers the new ID from then on.
  defp upsert_file(token, path, folder_id, opts, extra_params) do
    create_params = Keyword.put(extra_params, :name, opts[:name])

    case target_file_id(opts) do
      nil ->
        with {:ok, resp} <- create_file(token, path, folder_id, create_params) do
          remember_file_id(opts[:project_dir], resp["id"])
          {:ok, resp, :created}
        end

      id ->
        case update_file(token, id, path, create_params) do
          {:ok, resp} ->
            remember_file_id(opts[:project_dir], resp["id"])
            {:ok, resp, :updated}

          {:error, {:not_found, _reason}} ->
            with {:ok, resp} <- create_file(token, path, folder_id, create_params) do
              remember_file_id(opts[:project_dir], resp["id"])
              {:ok, resp, :created}
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc """
  Downloads the Drive file `file_id` to `opts[:out]`, the counterpart to
  `upload_file/2`. Loads the whole response into memory before writing it
  out (same trade-off as the upload path). Returns `{:ok, out_path}` or
  `{:error, reason}`.
  """
  def download_file(file_id, opts \\ []) do
    out_path = opts[:out]

    with {:ok, token} <- get_access_token(opts),
         {:ok, data} <- fetch_file_content(token, file_id),
         :ok <- File.write(out_path, data) do
      {:ok, out_path}
    end
  end

  @doc """
  Finds a Drive file by its exact name (case-sensitive) — the counterpart
  to `push`'s `name:` option, so `pull` can be pointed at a file by the
  name `push` gave it instead of its opaque Drive file ID. Only searches
  files this app itself created/can see (the `drive.file` scope already
  limits this — it isn't a search over your whole Drive). Returns
  `{:ok, file_id}`, or `{:error, reason}` if there's no match or more than
  one (a real Drive file ID is unambiguous; a name isn't guaranteed to
  be — Drive allows duplicate names).
  """
  def find_file_by_name(name, opts \\ []) do
    with {:ok, token} <- get_access_token(opts) do
      query = "name = '#{escape_query(name)}' and trashed = false"
      url = "https://www.googleapis.com/drive/v3/files?" <>
        URI.encode_query(%{"q" => query, "fields" => "files(id,name)"})

      case Req.get(url, [headers: [{"authorization", "Bearer #{token}"}]] ++ @transfer_opts) do
        {:ok, %{status: status, body: %{"files" => []}}} when status in 200..299 ->
          {:error,
           "no Google Drive file named #{inspect(name)} found among files this app can " <>
             "see — check the name (it's whatever `push` printed/named it, usually " <>
             "<project-dir-name>.zip.enc), or use --file-id instead"}

        {:ok, %{status: status, body: %{"files" => [%{"id" => id}]}}} when status in 200..299 ->
          {:ok, id}

        {:ok, %{status: status, body: %{"files" => files}}} when status in 200..299 ->
          ids = files |> Enum.map(& &1["id"]) |> Enum.join(", ")

          {:error,
           "#{length(files)} Google Drive files named #{inspect(name)} found — ambiguous, " <>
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

  defp prepare(path, opts) do
    with :ok <- ensure_file_exists(path),
         {:ok, token} <- get_access_token(opts) do
      folder_id = opts[:folder_id] || Config.google_drive_settings(opts[:project_dir]).folder_id
      {:ok, token, folder_id}
    end
  end

  defp get_access_token(opts) do
    settings = Config.google_drive_settings(opts[:project_dir])

    with :ok <- validate(settings) do
      refresh_access_token(settings.client_id, settings.client_secret, settings.refresh_token)
    end
  end

  defp fetch_file_content(token, file_id) do
    url = "https://www.googleapis.com/drive/v3/files/#{file_id}?alt=media"

    case Req.get(url, [headers: [{"authorization", "Bearer #{token}"}]] ++ @transfer_opts) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %{status: status, body: body}} ->
        {:error, "Google Drive download failed (#{status}): #{inspect(body)}"}

      {:error, reason} ->
        {:error, "Google Drive download failed: #{inspect(reason)}"}
    end
  end

  defp create_file(token, path, folder_id, optional_params) do
    fields = Keyword.get(optional_params, :fields, "id")
    name = optional_params[:name] || Path.basename(path)
    boundary = "edt-#{System.unique_integer([:positive])}"
    metadata_json = Jason.encode!(metadata_map(name, folder_id))
    body = multipart_related_body(metadata_json, File.read!(path), boundary)

    url = @upload_url <> "?uploadType=multipart&fields=" <> URI.encode_www_form(fields)

    headers = [
      {"authorization", "Bearer #{token}"},
      {"content-type", "multipart/related; boundary=#{boundary}"}
    ]

    case Req.post(url, [headers: headers, body: body] ++ @transfer_opts) do
      {:ok, %{status: status, body: %{"id" => _} = resp}} when status in 200..299 ->
        {:ok, resp}

      {:ok, %{status: status, body: resp_body}} ->
        {:error, "Google Drive upload failed (#{status}): #{inspect(resp_body)}"}

      {:error, reason} ->
        {:error, "Google Drive upload failed: #{inspect(reason)}"}
    end
  end

  # Sends metadata (just the name — not `parents`, since moving an existing
  # file between folders needs the addParents/removeParents query params,
  # not the request body) alongside the content on every update, not just
  # content-only, so a rename (e.g. a fixed-up `name:` after the fact)
  # takes effect on the next push instead of being stuck forever.
  defp update_file(token, file_id, path, optional_params) do
    fields = Keyword.get(optional_params, :fields, "id")
    name = optional_params[:name] || Path.basename(path)
    boundary = "edt-#{System.unique_integer([:positive])}"
    metadata_json = Jason.encode!(%{name: name})
    body = multipart_related_body(metadata_json, File.read!(path), boundary)

    url =
      @upload_url <>
        "/#{file_id}?uploadType=multipart&fields=" <> URI.encode_www_form(fields)

    headers = [
      {"authorization", "Bearer #{token}"},
      {"content-type", "multipart/related; boundary=#{boundary}"}
    ]

    case Req.patch(url, [headers: headers, body: body] ++ @transfer_opts) do
      {:ok, %{status: status, body: %{"id" => _} = resp}} when status in 200..299 ->
        {:ok, resp}

      {:ok, %{status: 404, body: resp_body}} ->
        {:error, {:not_found, "Google Drive update failed (404): #{inspect(resp_body)}"}}

      {:ok, %{status: status, body: resp_body}} ->
        {:error, "Google Drive update failed (#{status}): #{inspect(resp_body)}"}

      {:error, reason} ->
        {:error, "Google Drive update failed: #{inspect(reason)}"}
    end
  end

  defp metadata_map(name, folder_id) do
    case parents(folder_id) do
      nil -> %{name: name}
      list -> %{name: name, parents: list}
    end
  end

  defp multipart_related_body(metadata_json, file_data, boundary) do
    IO.iodata_to_binary([
      "--",
      boundary,
      "\r\n",
      "Content-Type: application/json; charset=UTF-8\r\n\r\n",
      metadata_json,
      "\r\n--",
      boundary,
      "\r\n",
      "Content-Type: application/octet-stream\r\n\r\n",
      file_data,
      "\r\n--",
      boundary,
      "--"
    ])
  end

  defp share_with_anyone(token, file_id) do
    connection = Connection.new(token)

    case Permissions.drive_permissions_create(connection, file_id,
           body: %Permission{type: "anyone", role: "reader"}
         ) do
      {:ok, %Permission{}} -> {:ok, :shared}
      {:error, reason} -> {:error, "could not make the Drive file link-shareable: #{inspect(reason)}"}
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
         "--client-id ID --client-secret SECRET` once (see README), then set " <>
         "EDT_GOOGLE_CLIENT_ID/EDT_GOOGLE_CLIENT_SECRET/EDT_GOOGLE_REFRESH_TOKEN or add " <>
         "google_client_id/google_client_secret/google_refresh_token to a config file."}
    end
  end
end
