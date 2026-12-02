defmodule Nest.ToolsFileMediaTest do
  use ExUnit.Case, async: true

  import Nest.Test.TmpCleanup

  alias Nest.LLM.ClientConfig
  alias Nest.Messages.Part
  alias Nest.Sandbox.Mounts
  alias Nest.Tools
  alias Nest.Tools.MediaKind

  # A real 1x1 PNG. `file --mime-type` reports image/png for these bytes, which
  # is what the authoritative check reads.
  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg=="
       )

  setup do
    workspace =
      Path.join([
        File.cwd!(),
        "_build",
        "tmp",
        "nest_file_media_#{System.unique_integer([:positive])}"
      ])

    File.mkdir_p!(workspace)
    on_exit(fn -> rm_tmp!(workspace, "nest_file_media_") end)

    {:ok, workspace: workspace}
  end

  # The client config carries the model's identity, `{provider, name}`: the
  # capability verdict is looked up for that pair, and every catalog stub here
  # uses provider `"local"`.
  defp ctx(model) do
    %{client_config: %ClientConfig{model: model, provider: "local"}, tool_call_id: "call_1"}
  end

  defp stub_catalog(models), do: Mimic.stub(Nest.Models, :list, fn -> models end)

  defp image_model do
    %{
      "name" => "vision-model",
      "provider" => "local",
      "multi_modal" => %{"input" => ["image"]}
    }
  end

  defp text_model do
    %{"name" => "text-model", "provider" => "local", "multi_modal" => %{"input" => []}}
  end

  defp unknown_model do
    %{"name" => "unknown-model", "provider" => "local", "multi_modal" => nil}
  end

  describe "MediaKind.from_path/1" do
    test "recognises the image extensions it can encode, and nothing else" do
      for name <- ["a.png", "a.PNG", "a.jpg", "a.jpeg", "a.gif", "a.webp"] do
        assert {:ok, :image} = MediaKind.from_path(name)
      end

      for name <- ["a.txt", "a.ex", "a.pdf", "noext", "", "a.png.bak", "a.bmp"] do
        assert MediaKind.from_path(name) == :text
      end

      assert MediaKind.from_path(nil) == :text
    end

    test "accepts only media types it can actually send" do
      # The extension is a hint; this map is the authority `detect/4` checks
      # against. A type missing here can never be attached.
      assert MediaKind.media_types() == %{
               "image/png" => :image,
               "image/jpeg" => :image,
               "image/gif" => :image,
               "image/webp" => :image
             }
    end
  end

  describe "the file-read media gate" do
    test "refuses a media read for a model that declares text-only input", %{
      workspace: workspace
    } do
      File.write!(Path.join(workspace, "shot.png"), @png)
      stub_catalog([text_model()])

      function = Tools.get_function("file-read", Mounts.new(workspace, nil))

      assert {:error, msg} = function.function.(%{"path" => "shot.png"}, ctx("text-model"))

      # The model is named, the detected type is named, and the model is told
      # what to do instead — this error is the whole remedy, since a media part
      # would be re-sent on every later request.
      assert msg =~ ~s("text-model")
      assert msg =~ "declares text-only input"
      assert msg =~ "shell-cmd"

      # No probe remedy: the provider answered, it just answered "no".
      refute msg =~ "probe-multimodal"
    end

    test "refuses a media read for a model whose input nothing declares", %{workspace: workspace} do
      File.write!(Path.join(workspace, "shot.png"), @png)
      stub_catalog([unknown_model()])

      function = Tools.get_function("file-read", Mounts.new(workspace, nil))

      assert {:error, msg} = function.function.(%{"path" => "shot.png"}, ctx("unknown-model"))

      assert msg =~ ~s("unknown-model")
      assert msg =~ "no modality metadata"

      # Both remedies are named, because this is the case they exist for.
      assert msg =~ "multi-modal"
      assert msg =~ "probe-multimodal"
      assert msg =~ "shell-cmd"

      # Silence is not a claim that the model is text-only.
      refute msg =~ "text-only"
    end

    test "answers for the agent's own provider, not another provider's copy", %{
      workspace: workspace
    } do
      # Two providers serve one name and disagree about it. The gate is asked for
      # the pair the agent runs on, so the *other* provider's positive claim must
      # not admit an image here.
      File.write!(Path.join(workspace, "shot.png"), @png)

      stub_catalog([
        %{
          "name" => "shared-name",
          "provider" => "images",
          "multi_modal" => %{"input" => ["image"]}
        },
        %{
          "name" => "shared-name",
          "provider" => "local",
          "multi_modal" => %{"input" => []}
        }
      ])

      function = Tools.get_function("file-read", Mounts.new(workspace, nil))

      assert {:error, msg} = function.function.(%{"path" => "shot.png"}, ctx("shared-name"))

      assert msg =~ "declares text-only input"
    end

    test "fails closed when the client config names no provider", %{workspace: workspace} do
      # The verdict is about a pair; half of one is not evidence about any
      # endpoint, so this refuses rather than answering by name.
      File.write!(Path.join(workspace, "shot.png"), @png)
      stub_catalog([image_model()])

      function = Tools.get_function("file-read", Mounts.new(workspace, nil))

      assert {:error, msg} =
               function.function.(%{"path" => "shot.png"}, %{
                 client_config: %ClientConfig{model: "vision-model"},
                 tool_call_id: "call_1"
               })

      assert msg =~ "model is not known"
    end
  end

  describe "the file-read media path" do
    test "attaches the image for a model that declares image input", %{workspace: workspace} do
      File.write!(Path.join(workspace, "shot.png"), @png)
      stub_catalog([image_model(), text_model()])

      function = Tools.get_function("file-read", Mounts.new(workspace, nil))

      assert {:ok, {:media, %Part.Media{} = part}} =
               function.function.(%{"path" => "shot.png"}, ctx("vision-model"))

      assert part.tool_call_id == "call_1"
      assert part.media_type == "image/png"
      assert part.bytes == byte_size(@png)
      # The sandbox path the agent used, not a host path.
      assert part.path == "shot.png"
      assert Base.decode64!(part.data) == @png
    end

    test "falls back to the text read when a media extension is lying", %{workspace: workspace} do
      # `file --mime-type` is the authority. A `.png` holding text is text, and
      # the extension must not force an attachment.
      File.write!(Path.join(workspace, "fake.png"), "just text")
      stub_catalog([image_model()])

      function = Tools.get_function("file-read", Mounts.new(workspace, nil))

      assert {:ok, "just text"} =
               function.function.(%{"path" => "fake.png"}, ctx("vision-model"))
    end

    test "attaches a media file whose path contains a colon", %{workspace: workspace} do
      # `file --mime-type` runs with `--brief` precisely so this cannot be
      # misparsed: splitting on the first colon would read `a:b.png: image/png`
      # and match nothing, silently demoting the read to text.
      File.write!(Path.join(workspace, "a:b.png"), @png)
      stub_catalog([image_model()])

      function = Tools.get_function("file-read", Mounts.new(workspace, nil))

      assert {:ok, {:media, %Part.Media{media_type: "image/png", path: "a:b.png"}}} =
               function.function.(%{"path" => "a:b.png"}, ctx("vision-model"))
    end
  end
end
