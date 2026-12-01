# frozen_string_literal: true

require "activerecord-bitemporal/bitemporal_checker"
module ActiveRecord
  module Bitemporal
    using BitemporalChecker

    module Optionable
      def bitemporal_option
        ::ActiveRecord::Bitemporal.merge_by(bitemporal_option_storage)
      end

      def bitemporal_option_merge!(other)
        self.bitemporal_option_storage = bitemporal_option.merge other
      end

      def with_bitemporal_option(**opt)
        tmp_opt = bitemporal_option_storage
        self.bitemporal_option_storage = tmp_opt.merge(opt)
        yield self
      ensure
        self.bitemporal_option_storage = tmp_opt
      end
    private
      def bitemporal_option_storage
        @bitemporal_option_storage ||= {}
      end

      def bitemporal_option_storage=(value)
        @bitemporal_option_storage = value
      end
    end

    # Add Optionable to Bitemporal
    # Example:
    # ActiveRecord::Bitemporal.valid_at("2018/4/1") {
    #   # in valid_datetime is "2018/4/1".
    # }
    module ::ActiveRecord::Bitemporal
      class Current < ActiveSupport::CurrentAttributes
        attribute :option
      end

      class << self
        include Optionable

        def valid_at(datetime, &block)
          with_bitemporal_option(ignore_valid_datetime: false, valid_datetime: datetime, &block)
        end

        def valid_at!(datetime, &block)
          with_bitemporal_option(ignore_valid_datetime: false, valid_datetime: datetime, force_valid_datetime: true, &block)
        end

        def valid_datetime
          bitemporal_option[:valid_datetime]&.in_time_zone
        end

        def valid_date
          valid_datetime&.to_date
        end

        def ignore_valid_datetime(&block)
          with_bitemporal_option(ignore_valid_datetime: true, valid_datetime: nil, &block)
        end

        def transaction_at(datetime, &block)
          with_bitemporal_option(ignore_transaction_datetime: false, transaction_datetime: datetime, &block)
        end

        def transaction_at!(datetime, &block)
          with_bitemporal_option(ignore_transaction_datetime: false, transaction_datetime: datetime, force_transaction_datetime: true, &block)
        end

        def transaction_datetime
          bitemporal_option[:transaction_datetime]&.in_time_zone
        end

        def ignore_transaction_datetime(&block)
          with_bitemporal_option(ignore_transaction_datetime: true, transaction_datetime: nil, &block)
        end

        def bitemporal_at(datetime, &block)
          transaction_at(datetime) { valid_at(datetime, &block) }
        end

        def bitemporal_at!(datetime, &block)
          transaction_at!(datetime) { valid_at!(datetime, &block) }
        end

        def merge_by(option)
          option_ = option.dup
          if bitemporal_option_storage[:force_valid_datetime]
            option_.merge!(valid_datetime: bitemporal_option_storage[:valid_datetime])
          end

          if bitemporal_option_storage[:force_transaction_datetime]
            option_.merge!(transaction_datetime: bitemporal_option_storage[:transaction_datetime])
          end

          bitemporal_option_storage.merge(option_)
        end
      private
        def bitemporal_option_storage
          Current.option ||= {}
        end

        def bitemporal_option_storage=(value)
          Current.option = value
        end
      end
    end

    module Relation
      module BitemporalIdAsPrimaryKey # :nodoc:
        module PrimaryKeyOverrides # :nodoc:
          def primary_key
            bitemporal_id_key
          end

          # Rails 8.2 refers to `model.primary_key_definition` instead of
          # `primary_key` in the finder methods overridden below, so `model`
          # returns a proxy whose `primary_key_definition` is bitemporal_id
          # only while they run.
          # cf. https://github.com/rails/rails/blob/ad04193d6778f8b88311133e3a21846353da41fc/activerecord/lib/active_record/relation/finder_methods.rb
          if ActiveRecord.version >= Gem::Version.new("8.2.0.a")
            class ModelWithBitemporalIdAsPrimaryKey # :nodoc:
              attr_reader :primary_key_definition

              delegate_missing_to :@model

              def initialize(model)
                @model = model
                @primary_key_definition = ActiveRecord::Key.for(model.bitemporal_id_key)
              end
            end

            def model
              @bitemporal_model_proxy || super
            end

            private

            # Don't carry the proxy over to relations spawned from this one, so
            # that records are loaded with the original model.
            def initialize_copy(other)
              @bitemporal_model_proxy = nil
              super
            end

            def with_bitemporal_id_as_primary_key
              tmp = @bitemporal_model_proxy
              @bitemporal_model_proxy = ModelWithBitemporalIdAsPrimaryKey.new(model)
              yield
            ensure
              @bitemporal_model_proxy = tmp
            end

            def find_one(id)
              with_bitemporal_id_as_primary_key { super }
            end

            def find_some(ids)
              with_bitemporal_id_as_primary_key { super }
            end

            def find_some_ordered(ids)
              with_bitemporal_id_as_primary_key { super }
            end

            def cast_primary_key(id)
              with_bitemporal_id_as_primary_key { super }
            end
          end
        end

        private

        # Generate a method that temporarily changes the primary key to
        # bitemporal_id for localizing the effect of the change to only the
        # method specified by `name`.
        #
        # DO NOT use this method outside of this module.
        def use_bitemporal_id_as_primary_key(name) # :nodoc:
          module_eval <<~RUBY, __FILE__, __LINE__ + 1
            def #{name}(...)
              all.spawn.yield_self { |relation|
                relation.extend(
                  ::ActiveRecord::Bitemporal::Relation::
                    BitemporalIdAsPrimaryKey::PrimaryKeyOverrides
                )

                relation.method(:#{name}).super_method.call(...)
              }
            end
          RUBY
        end
      end
      extend BitemporalIdAsPrimaryKey

      module Finder
        extend BitemporalIdAsPrimaryKey

        use_bitemporal_id_as_primary_key :find

        if ActiveRecord.version >= Gem::Version.new("8.0.0")
          use_bitemporal_id_as_primary_key :exists?
        end

        def find_at_time!(datetime, *ids)
          valid_at(datetime).find(*ids)
        end

        def find_at_time(datetime, *ids)
          find_at_time!(datetime, *ids)
        rescue ActiveRecord::RecordNotFound
          expects_array = ids.first.kind_of?(Array) || ids.size > 1
          expects_array ? [] : nil
        end
      end
      include Finder

      if ActiveRecord.version >= Gem::Version.new("8.0.0")
        use_bitemporal_id_as_primary_key :ids

        # Ensure that AR::Batches
        # (https://github.com/rails/rails/blob/v8.0.5/activerecord/lib/active_record/relation/batches.rb)
        # works with `bitemporal_id` as the primary key in Rails 8+.
        use_bitemporal_id_as_primary_key :find_each
        use_bitemporal_id_as_primary_key :find_in_batches
        use_bitemporal_id_as_primary_key :in_batches

        # Ensure that `#excluding` and `#without`
        # (https://github.com/rails/rails/blob/v8.0.5/activerecord/lib/active_record/relation/query_methods.rb#L1548-L1591)
        # work with `bitemporal_id` as the primary key in Rails 8+.
        use_bitemporal_id_as_primary_key :excluding
        use_bitemporal_id_as_primary_key :without
      end

      # Rails 8.2 looks up the record by `ActiveRecord::Key#where_hash`, which
      # refers to `id`, so override `include?` to look up by bitemporal_id as
      # before.
      if ActiveRecord.version >= Gem::Version.new("8.2.0.a")
        def include?(record)
          return false unless record.is_a?(model)

          if loaded? || offset_value || limit_value || having_clause.any?
            records.include?(record)
          else
            exists?(record.id)
          end
        end
      end

      def build_arel(*)
        ActiveRecord::Bitemporal.with_bitemporal_option(**bitemporal_option) {
          super
        }
      end

      def load
        return super if loaded?

        # このタイミングで先読みしているアソシエーションが読み込まれるので時間を固定
        relation = ActiveRecord::Bitemporal.with_bitemporal_option(**bitemporal_option) { super }

        return relation if relation.empty?

        valid_datetime_ = valid_datetime
        if ActiveRecord::Bitemporal.valid_datetime.nil? && (bitemporal_value[:with_valid_datetime].nil? || bitemporal_value[:with_valid_datetime] == :default_scope || valid_datetime_.nil?)
          valid_datetime_ = nil
        end

        transaction_datetime_ = transaction_datetime
        if ActiveRecord::Bitemporal.transaction_datetime.nil? && (bitemporal_value[:with_transaction_datetime].nil? || bitemporal_value[:with_transaction_datetime] == :default_scope || transaction_datetime_.nil?)
          transaction_datetime_ = nil
        end

        return relation if valid_datetime_.nil? && transaction_datetime_.nil?

        relation.each do |record|
          record.send(:bitemporal_option_storage)[:valid_datetime] = valid_datetime_ if valid_datetime_
          record.send(:bitemporal_option_storage)[:transaction_datetime] = transaction_datetime_ if transaction_datetime_
        end

        relation
      end

      # Use original primary_key for Active Record 8.0+ as much as possible
      # to avoid issues with patching primary_key of AR::Relation globally.
      if ActiveRecord.version < Gem::Version.new("8.0.0")
        def primary_key
          bitemporal_id_key
        end
      end
    end

    # create, update, destroy に処理をフックする
    module Persistence
      module EachAssociation
        refine ActiveRecord::Persistence do
          def each_association(
            deep: false,
            ignore_associations: [],
            only_cached: false,
            &block
          )
            klass = self.class
            enum = Enumerator.new { |y|
              reflections = klass.reflect_on_all_associations
              reflections.each { |reflection|
                next if only_cached && !association_cached?(reflection.name)

                associations = reflection.collection? ? public_send(reflection.name) : [public_send(reflection.name)]
                associations.compact.each { |asso|
                  next if ignore_associations.include? asso
                  ignore_associations << asso
                  y << asso
                  asso.each_association(deep: deep, ignore_associations: ignore_associations, only_cached: only_cached) { |it| y << it } if deep
                }
              }
              self
            }
            enum.each(&block)
          end
        end
      end
      using EachAssociation

      module PersistenceOptionable
        include Optionable

        def force_update(&block)
          with_bitemporal_option(force_update: true, &block)
        end

        def force_update?
          bitemporal_option[:force_update].present?
        end

        def valid_at(datetime, &block)
          with_bitemporal_option(valid_datetime: datetime, &block)
        end

        def transaction_at(datetime, &block)
          with_bitemporal_option(transaction_datetime: datetime, &block)
        end

        def bitemporal_at(datetime, &block)
          transaction_at(datetime) { valid_at(datetime, &block) }
        end

        def bitemporal_option_merge_with_association!(other)
          bitemporal_option_merge!(other)

          # Only cached associations will be walked for performance issues
          each_association(deep: true, only_cached: true).each do |association|
            next unless association.respond_to?(:bitemporal_option_merge!)
            association.bitemporal_option_merge!(other)
          end
        end

        def valid_datetime
          bitemporal_option[:valid_datetime]&.in_time_zone
        end

        def valid_date
          valid_datetime&.to_date
        end

        def transaction_datetime
          bitemporal_option[:transaction_datetime]&.in_time_zone
        end
      end
      include PersistenceOptionable

      using Module.new {
        refine Persistence do
          def build_new_instance
            self.class.new.tap { |it|
              (self.class.column_names - %w(id type created_at updated_at) - bitemporal_ignore_update_columns.map(&:to_s)).each { |name|
                # 生のattributesの値でなく、ラッパーメソッド等を考慮してpublic_send(name)する
                it.public_send("#{name}=", public_send(name))
              }
            }
          end

          def has_column?(name)
            self.class.column_names.include? name.to_s
          end

          def assign_transaction_to(value)
            if has_column?(:deleted_at)
              assign_attributes(transaction_to: value, deleted_at: value)
            else
              assign_attributes(transaction_to: value)
            end
          end

          def update_transaction_to(value)
            if has_column?(:deleted_at)
              update_columns(transaction_to: value, deleted_at: value)
            else
              update_columns(transaction_to: value)
            end
          end
        end

        refine ActiveRecord::Base do
          # MEMO: Do not copy bitemporal internal status
          def dup(*)
            super.tap { |itself|
              itself.instance_exec do
                @_swapped_id_previously_was = nil
                @_swapped_id = nil
                @previously_force_updated = false
              end unless itself.frozen?
            }
          end
        end
      }

      def _create_record(attribute_names = self.attribute_names)
        bitemporal_assign_initialize_value(valid_datetime: self.valid_datetime)

        ActiveRecord::Bitemporal.valid_at!(self[valid_from_key]) {
          super()
        }
      end

      def save(**)
        ActiveRecord::Base.transaction(requires_new: true) do
          self.class.where(bitemporal_id: self.id).lock!.pluck(:id) if self.id
          super
        end
      end

      def save!(**)
        ActiveRecord::Base.transaction(requires_new: true) do
          self.class.where(bitemporal_id: self.id).lock!.pluck(:id) if self.id
          super
        end
      end

      def _update_row(attribute_names, attempted_action = 'update')
        current_valid_record, before_instance, after_instance = bitemporal_build_update_records(valid_datetime: self.valid_datetime, force_update: self.force_update?)

        # MEMO: このメソッドに来るまでに validation が発動しているので、以後 validate は考慮しなくて大丈夫
        ActiveRecord::Base.transaction(requires_new: true) do
          current_valid_record&.update_transaction_to(current_valid_record.transaction_to)
          before_instance&.save_without_bitemporal_callbacks!(validate: false)
          # NOTE: after_instance always exists
          after_instance.save_without_bitemporal_callbacks!(validate: false)
          @previously_force_updated = self.force_update?

          # update 後に新しく生成したインスタンスのデータを移行する
          @_swapped_id_previously_was = swapped_id
          @_swapped_id = after_instance.swapped_id
          self[valid_from_key] = after_instance[valid_from_key]
          self[valid_to_key] = after_instance[valid_to_key]
          self.transaction_from = after_instance.transaction_from
          self.transaction_to = after_instance.transaction_to

          1
        # MEMO: Must return false instead of nil, if `#_update_row` failure.
        end || false
      end

      def destroy(force_delete: false, operated_at: nil)
        return super() if force_delete

        ActiveRecord::Base.transaction(requires_new: true) do
          @destroyed = false
          _run_destroy_callbacks {
            operated_at ||= Time.current
            target_datetime = valid_datetime || operated_at

            duplicated_instance = bitemporal_build_destroy_record(target_datetime: target_datetime)

            @destroyed = update_transaction_to(operated_at)
            @previously_force_updated = force_update?

            # force_update の場合は削除時の状態の履歴を残さない
            unless force_update?
              # 削除時の状態を履歴レコードとして保存する
              duplicated_instance[valid_to_key] = target_datetime
              duplicated_instance.transaction_from = operated_at
              duplicated_instance.save_without_bitemporal_callbacks!(validate: false)
              if @destroyed
                @_swapped_id_previously_was = swapped_id
                @_swapped_id = duplicated_instance.swapped_id
                self[valid_from_key] = duplicated_instance[valid_from_key]
                self[valid_to_key] = duplicated_instance[valid_to_key]
                self.transaction_from = duplicated_instance.transaction_from
                self.transaction_to = duplicated_instance.transaction_to
              end
            end
          }
          raise ActiveRecord::RecordInvalid unless @destroyed

          self
        end
      rescue => e
        @destroyed = false
        @_association_destroy_exception = ActiveRecord::RecordNotDestroyed.new("Failed to destroy the record: class=#{e.class}, message=#{e.message}", self)
        @_association_destroy_exception.set_backtrace(e.backtrace)
        false
      end

      # MEMO: Since Rails 7.1 #_find_record refers to a record with find_by!(@primary_key => id)
      #       But if @primary_key is "id", it can't refer to the intended record, so we hack it to refer to the record based on self.class.bitemporal_id_key
      #       see: https://github.com/rails/rails/blob/v7.1.0/activerecord/lib/active_record/persistence.rb#L1152-#L1171
      def _find_record(*)
        tmp_primary_key, @primary_key = @primary_key, self.class.bitemporal_id_key
        super
      ensure
        @primary_key = tmp_primary_key
      end

      module ::ActiveRecord::Persistence
        # MEMO: Must be override ActiveRecord::Persistence#reload
        alias_method :active_record_bitemporal_original_reload, :reload unless method_defined? :active_record_bitemporal_original_reload
        def reload(options = nil)
          return active_record_bitemporal_original_reload(options) unless self.class.bi_temporal_model?

          self.class.connection.clear_query_cache

          fresh_object =
            ActiveRecord::Bitemporal.with_bitemporal_option(**bitemporal_option) {
              if apply_scoping?(options)
                _find_record(options)
              else
                self.class.unscoped { self.class.bitemporal_default_scope.scoping { _find_record(options) } }
              end
            }

          @association_cache = fresh_object.instance_variable_get(:@association_cache)
          @attributes = fresh_object.instance_variable_get(:@attributes)
          @new_record = false
          @previously_new_record = false
          # NOTE: Hook to copying swapped_id
          @_swapped_id_previously_was = nil
          @_swapped_id = fresh_object.swapped_id
          @previously_force_updated = false
          self
        end
      end

      private

      def bitemporal_assign_initialize_value(valid_datetime:, current_time: Time.current)
        # 自身の `valid_from` を設定
        self[valid_from_key] = valid_datetime || current_time if self[valid_from_key] == ActiveRecord::Bitemporal::DEFAULT_VALID_FROM

        self.transaction_from = current_time if self.transaction_from == ActiveRecord::Bitemporal::DEFAULT_TRANSACTION_FROM

         # Assign only if defined created_at and deleted_at
        if has_column?(:created_at)
          self.transaction_from = self.created_at if changes.key?("created_at")
          self.created_at = self.transaction_from
        end
        if has_column?(:deleted_at)
          self.transaction_to = self.deleted_at if changes.key?("deleted_at")
          self.deleted_at = self.transaction_to == ActiveRecord::Bitemporal::DEFAULT_TRANSACTION_TO ? nil : self.transaction_to
        end
      end

      def bitemporal_build_update_records(valid_datetime:, current_time: Time.current, force_update: false)
        target_datetime = valid_datetime || current_time
        # NOTE: force_update の場合は自身のレコードを取得するような時間を指定しておく
        target_datetime = attribute_changed?(valid_from_key) ? attribute_was(valid_from_key) : self[valid_from_key] if force_update

        # 対象基準日において有効なレコード
        # NOTE: 論理削除対象
        current_valid_record = self.class.find_at_time(target_datetime, self.id)&.tap { |record|
          # 元々の id を詰めておく
          record.id = record.swapped_id
          record.clear_changes_information
        }

        # 履歴データとして保存する新しいインスタンス
        # NOTE: 以前の履歴データ(現時点で有効なレコードを元にする)
        before_instance = current_valid_record.dup
        # NOTE: 以降の履歴データ(自身のインスタンスを元にする)
        after_instance = build_new_instance

        # force_update の場合は既存のレコードを論理削除した上で新しいレコードを生成する
        if current_valid_record.present? && force_update
          # 有効なレコードは論理削除する
          current_valid_record.assign_transaction_to(current_time)
          # 以前の履歴データは valid_from/to を更新しないため、破棄する
          before_instance = nil
          # 以降の履歴データはそのまま保存
          after_instance.transaction_from = current_time

        # 有効なレコードがある場合
        elsif current_valid_record.present?
          # 有効なレコードは論理削除する
          current_valid_record.assign_transaction_to(current_time)

          # 以前の履歴データは valid_to を詰めて保存
          before_instance[valid_to_key] = target_datetime
          if before_instance.valid_from_cannot_be_greater_equal_than_valid_to
            message = "#{valid_from_key} #{before_instance[valid_from_key]} can't be " \
                      "greater than or equal to #{valid_to_key} #{before_instance[valid_to_key]} " \
                      "for #{self.class} with bitemporal_id=#{bitemporal_id}"
            raise ValidDatetimeRangeError.new(message)
          end
          before_instance.transaction_from = current_time

          # 以降の履歴データは valid_from と valid_to を調整して保存する
          after_instance[valid_from_key] = target_datetime
          after_instance[valid_to_key] = current_valid_record[valid_to_key]
          if after_instance.valid_from_cannot_be_greater_equal_than_valid_to
            message = "#{valid_from_key} #{after_instance[valid_from_key]} can't be " \
                      "greater than or equal to #{valid_to_key} #{after_instance[valid_to_key]} " \
                      "for #{self.class} with bitemporal_id=#{bitemporal_id}"
            raise ValidDatetimeRangeError.new(message)
          end
          after_instance.transaction_from = current_time

        # 有効なレコードがない場合
        else
          # 一番近い未来にある Instance を取ってきて、その valid_from を valid_to に入れる
          nearest_instance = self.class.where(bitemporal_id: bitemporal_id).ignore_valid_datetime.valid_from_gt(target_datetime).order(valid_from_key => :asc).first
          if nearest_instance.nil?
            message = "Update failed: Couldn't find #{self.class} with 'bitemporal_id'=#{self.bitemporal_id} and '#{valid_from_key}' > #{target_datetime}"
            raise ActiveRecord::RecordNotFound.new(message, self.class, "bitemporal_id", self.bitemporal_id)
          end

          # 有効なレコードは存在しない
          current_valid_record = nil

          # 以前の履歴データは有効なレコードを基準に生成するため、存在しない
          before_instance = nil

          # 以降の履歴データは valid_from と valid_to を調整して保存する
          after_instance[valid_from_key] = target_datetime
          after_instance[valid_to_key] = nearest_instance[valid_from_key]
          after_instance.transaction_from = current_time
        end

        [current_valid_record, before_instance, after_instance]
      end

      def bitemporal_build_destroy_record(target_datetime:)
        self.class.find_at_time(target_datetime, self.id).dup
      end
    end

    module Uniqueness
      require_relative "./scope.rb"
      using ::ActiveRecord::Bitemporal::Scope::ActiveRecordRelationScope

      private

      def scope_relation(record, relation)
        finder_class = find_finder_class_for(record)
        return super unless finder_class.bi_temporal_model?

        relation = super(record, relation)

        target_datetime = record.valid_datetime || Time.current

        valid_from = record[record.valid_from_key].yield_self { |valid_from|
          # NOTE: valid_from が初期値の場合は現在の時間を基準としてバリデーションする
          # valid_from が初期値の場合は Persistence#_create_record に Time.current が割り当てられる為
          # バリデーション時と生成時で若干時間がずれてしまうことには考慮する
          if valid_from == ActiveRecord::Bitemporal::DEFAULT_VALID_FROM
            target_datetime
          # NOTE: 新規作成時以外では target_datetime の値を基準としてバリデーションする
          # 更新時にバリデーションする場合、valid_from の時間ではなくて target_datetime の時間を基準としているため
          # valid_from を基準としてしまうと整合性が取れなくなってしまう
          elsif !record.new_record?
            target_datetime
          else
            valid_from
          end
        }

        # MEMO: `force_update` does not refer to `valid_datetime`
        valid_from = record[record.valid_from_key] if record.force_update?

        valid_to = record[record.valid_to_key].yield_self { |valid_to|
          # NOTE: `cover?` may give incorrect results, when the time zone is not UTC and `valid_from` is date type
          #   Therefore, cast to type of `valid_from`
          record_valid_time = finder_class.type_for_attribute(record.valid_from_key).cast(record.valid_datetime)
          # レコードを更新する時に valid_datetime が valid_from ~ valid_to の範囲外だった場合、
          #   一番近い未来の履歴レコードを参照して更新する
          # という仕様があるため、それを考慮して valid_to を設定する
          if (record_valid_time && (record[record.valid_from_key]...record[record.valid_to_key]).cover?(record_valid_time)) == false && (record.persisted?)
            finder_class.ignore_valid_datetime.where(bitemporal_id: record.bitemporal_id).valid_from_gteq(target_datetime).order(record.valid_from_key => :asc).first[record.valid_from_key]
          else
            valid_to
          end
        }

        valid_at_scope = finder_class.unscoped.ignore_valid_datetime
            .valid_from_lt(valid_to).valid_to_gt(valid_from)
            .yield_self { |scope|
              # MEMO: #dup などでコピーした場合、id は存在しないが swapped_id のみ存在するケースがあるので
              # id と swapped_id の両方が存在する場合のみクエリを追加する
              record.id && record.swapped_id ? scope.where.not(id: record.swapped_id) : scope
            }

        # MEMO: Must refer Time.current, when not new record
        #       Because you don't want transaction_from to be rewritten
        transaction_from = if record.transaction_from == ActiveRecord::Bitemporal::DEFAULT_TRANSACTION_FROM
                             Time.current
                           elsif !record.new_record?
                             Time.current
                           else
                             record.transaction_from
                           end
        transaction_to = record.transaction_to || ActiveRecord::Bitemporal::DEFAULT_TRANSACTION_TO
        transaction_at_scope = finder_class.unscoped
          .transaction_to_gt(transaction_from)
          .transaction_from_lt(transaction_to)

        relation.merge(valid_at_scope.with_valid_datetime).merge(transaction_at_scope.with_transaction_datetime)
      end
    end
  end
end
