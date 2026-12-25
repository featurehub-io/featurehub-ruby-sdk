# frozen_string_literal: true

# Sets environment variables for one example
module EnvironmentHelper
  def with_env(vars)
    before = vars.to_h { |name, _| [name, ENV.fetch(name, nil)] }
    ENV.update(vars)
    yield
  ensure
    ENV.update(before)
  end
end
