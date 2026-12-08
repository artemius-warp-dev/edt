defmodule EncryptDecryptTool.ScheduleTest do
  # Touches env vars (EDT_NONINTERACTIVE, EDT_CONFIG_FILE, ...) — not async.
  use ExUnit.Case, async: false

  alias EncryptDecryptTool.{Archive, DirState, Prompt, Schedule, Sync}

  @env_vars ~w(EDT_CONFIG_FILE EDT_NONINTERACTIVE EDT_PASSWORD EDT_EXCLUDE)

  setup do
    root = Path.join(System.tmp_dir!(), "edt-schedule-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    System.put_env("EDT_CONFIG_FILE", Path.join(root, "no-such-config.exs"))

    on_exit(fn ->
      File.rm_rf!(root)
      Enum.each(@env_vars, &System.delete_env/1)
    end)

    %{root: root}
  end

  describe "unit_name/1" do
    test "is readable, stable, and unique per full path" do
      name = Schedule.unit_name("/home/me/My Project!")
      assert name =~ ~r/^edt-push-My-Project-[0-9a-f]{8}$/
      assert name == Schedule.unit_name("/home/me/My Project!")
      refute name == Schedule.unit_name("/other/My Project!")
    end
  end

  describe "unit files" do
    test "service quotes paths and escapes systemd specifiers" do
      unit =
        Schedule.service_unit("/data/50% \"off\" $HOME", "/opt/edt", [{"PATH", "/usr/bin:/bin"}])

      assert unit =~ ~s(Environment="EDT_NONINTERACTIVE=1")
      assert unit =~ ~s(Environment="PATH=/usr/bin:/bin")

      assert unit =~
               ~s(ExecStart="/opt/edt" "push" "--dir" "/data/50%% \\"off\\" $$HOME" "--if-changed")

      assert unit =~ "Type=oneshot"
    end

    test "timer for --every and --on-calendar" do
      every = Schedule.timer_unit("/d", {:every, "30min"})
      assert every =~ "OnUnitInactiveSec=30min"
      assert every =~ "WantedBy=timers.target"

      calendar = Schedule.timer_unit("/d", {:on_calendar, "daily"})
      assert calendar =~ "OnCalendar=daily"
      assert calendar =~ "Persistent=true"
    end

    test "systemd-analyze accepts the generated units", %{root: root} do
      analyze = System.find_executable("systemd-analyze")
      exe = System.find_executable("true")

      if analyze && exe do
        name = Schedule.unit_name(root)
        File.write!(Path.join(root, name <> ".service"), Schedule.service_unit(root, exe, []))
        File.write!(Path.join(root, name <> ".timer"), Schedule.timer_unit(root, {:every, "1h"}))

        {output, status} =
          System.cmd(analyze, ["verify", "--user", Path.join(root, name <> ".timer")],
            stderr_to_stdout: true
          )

        assert status == 0, output
      end
    end
  end

  test "schedule refuses when the password lives only in an env var", %{root: root} do
    System.put_env("EDT_PASSWORD", "only-in-env")

    assert {:error, reason} =
             Schedule.schedule(root, bin: System.find_executable("true") || "/bin/true")

    assert reason =~ "only sees config files"
    assert reason =~ "password"
  end

  describe "push --if-changed" do
    setup %{root: root} do
      File.write!(Path.join(root, "a.txt"), "hello")
      :ok
    end

    test "skips without touching the network when nothing changed", %{root: root} do
      {:ok, fingerprint} = Archive.fingerprint(root, [DirState.filename()])
      DirState.put(root, fingerprint: fingerprint)

      # No Google config at all: reaching the network would fail.
      assert {:ok, msg} = Sync.push(root, if_changed: true, password: "pw")
      assert msg =~ "skipped"
    end

    test "goes ahead when a file changed", %{root: root} do
      {:ok, fingerprint} = Archive.fingerprint(root, [DirState.filename()])
      DirState.put(root, fingerprint: fingerprint)
      File.write!(Path.join(root, "a.txt"), "hello, changed")

      assert {:error, reason} = Sync.push(root, if_changed: true, password: "pw")
      assert reason =~ "missing Google Drive config"
    end

    test "the state file itself never counts as a change", %{root: root} do
      {:ok, before} = Archive.fingerprint(root, [DirState.filename()])
      DirState.put(root, file_id: "abc", fingerprint: before)
      assert {:ok, ^before} = Archive.fingerprint(root, [DirState.filename()])
    end
  end

  test "DirState merges keys instead of overwriting", %{root: root} do
    DirState.put(root, file_id: "abc")
    DirState.put(root, fingerprint: "f")
    assert DirState.get(root, :file_id) == "abc"
    assert DirState.get(root, :fingerprint) == "f"
  end

  test "non-interactive mode errors instead of prompting for a password", %{root: root} do
    System.put_env("EDT_NONINTERACTIVE", "1")
    assert {:error, reason} = Prompt.resolve(nil, "Password: ", root)
    assert reason =~ "non-interactively"

    File.write!(Path.join(root, ".edt.exs"), ~s(%{password: "from-file"}))
    assert {:ok, "from-file"} = Prompt.resolve(nil, "Password: ", root)
  end
end
