# frozen_string_literal: true

begin
  require "globalid"
rescue LoadError
  # If GlobalID is not available, we skip the GlobalID integration.
  return
end

module ActiveRecord
  module Bitemporal
    module GlobalID
      extend ActiveSupport::Concern

      GLOBAL_ID_APP = "bitemporal"

      # Per-class `global_id_app` requires globalid 1.5.0 or later.
      PER_CLASS_APP_SUPPORTED = Gem::Version.new(::GlobalID::VERSION) >= Gem::Version.new("1.5.0")

      prepended do
        include ::GlobalID::Identification
        self.global_id_app = GLOBAL_ID_APP if PER_CLASS_APP_SUPPORTED
      end

      unless PER_CLASS_APP_SUPPORTED
        def to_global_id(options = {})
          super(options.merge(app: GLOBAL_ID_APP))
        end
        alias to_gid to_global_id
      end

      class BitemporalLocator < ::GlobalID::Locator::BaseLocator
        private

        # @override https://github.com/rails/globalid/blob/v1.5.0/lib/global_id/locator.rb#L257
        def primary_key(model_class)
          model_class.respond_to?(:bitemporal_id_key) ? model_class.bitemporal_id_key : :id
        end
      end
    end
  end
end

unless ActiveRecord::Bitemporal::GlobalID::PER_CLASS_APP_SUPPORTED
  ActiveSupport::Deprecation.new("9.0.0", "activerecord-bitemporal").warn(
    "Support for globalid < 1.5.0 is deprecated and will be removed in activerecord-bitemporal 9.0.0. " \
    "Please upgrade globalid to 1.5.0 or later (loaded: #{::GlobalID::VERSION})."
  )
end

# BiTemporal Data Model requires default scope, so `UnscopedLocator` cannot be used.
GlobalID::Locator.use(
  ActiveRecord::Bitemporal::GlobalID::GLOBAL_ID_APP,
  ActiveRecord::Bitemporal::GlobalID::BitemporalLocator.new
)
