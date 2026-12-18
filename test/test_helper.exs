ExUnit.start(capture_log: true)

# Each run gets a data dir of its own; see config/runtime.exs.
ExUnit.after_suite(fn _ -> File.rm_rf!(Application.fetch_env!(:huismus, :data_dir)) end)
