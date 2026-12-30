# frozen_string_literal: true

require "English"
require "open3"

module Brainiac
  module Plugins
    module Discord
      # Discord message handler — the main dispatch function.
      #
      # Handles incoming messages: authorization, cross-agent routing, project detection,
      # worktree management, prompt building, agent spawning, and response monitoring.
      module Message # rubocop:disable Metrics/ModuleLength
        class << self # rubocop:disable Metrics/ClassLength
          def handle(message, agent_key, bot_token, bot_user_id)
            channel_id = message["channel_id"]
            message_id = message["id"]
            author = message["author"]
            content = message["content"] || ""
            is_bot = !author["bot"].nil?

            sender_agent_key = Gateway.detect_sender_agent(author, agent_key) if is_bot
            return if is_bot && !sender_agent_key

            mentions = message["mentions"] || []
            mentioned = mentions.any? { |m| m["id"].to_s == bot_user_id.to_s } ||
                        content.match?(/<@!?#{Regexp.escape(bot_user_id.to_s)}>/) ||
                        role_mentioned?(message, content, agent_key)
            return if sender_agent_key && !validate_cross_agent_dispatch(sender_agent_key, agent_key, mentioned, content, channel_id)

            is_reply_to_bot, referenced_message = detect_reply_to_bot(message, channel_id, mentioned, bot_token, bot_user_id)
            channel_info, is_thread, is_dm, in_own_thread = detect_channel_context(message, channel_id, mentioned, is_reply_to_bot, bot_token,
                                                                                   bot_user_id)
            return if should_stand_down?(in_own_thread, mentioned, is_reply_to_bot, is_bot, agent_key, mentions, content)

            is_thread_participant = !mentioned && !in_own_thread && is_thread &&
                                    thread_participant?(channel_id, message_id, bot_user_id, bot_token)
            return unless mentioned || in_own_thread || is_dm || is_reply_to_bot || is_thread_participant

            # When another agent is explicitly mentioned, thread participants who weren't
            # addressed should not activate — the message was directed at someone specific.
            return if is_thread_participant && other_agent_mentioned?(mentions, content, agent_key)

            accept(message, agent_key, bot_token, bot_user_id,
                   mentioned: mentioned, is_reply_to_bot: is_reply_to_bot, in_own_thread: in_own_thread,
                   referenced_message: referenced_message, channel_info: channel_info, is_thread: is_thread, is_dm: is_dm)
          end

          # Run a message that has passed the "is this for me?" gates in handle.
          # A message another machine handed over through the hub (relayed) enters
          # here: the leader that heard it already made those decisions, and this
          # machine has no gateway to make them with.
          def accept(message, agent_key, bot_token, bot_user_id, mentioned:, is_reply_to_bot:, in_own_thread:,
                     referenced_message: nil, channel_info: nil, is_thread: false, is_dm: false, relayed: false)
            channel_id = message["channel_id"]
            message_id = message["id"]
            author = message["author"]
            content = message["content"] || ""
            is_bot = !author["bot"].nil?
            discord_user = author["username"]
            discord_user_id = author["id"]
            agent_name = agent_display_name(agent_key) || agent_key.capitalize

            record_human_comment("discord-#{channel_id}") unless is_bot

            clean_content = prepare_content(content, bot_user_id)
            channel_info, is_thread, is_dm = ensure_channel_info(channel_info, is_thread, is_dm, channel_id, bot_token)

            # Multi-machine: the work may belong on another machine. Decide before
            # downloading attachments or touching a worktree here.
            authorized = false
            if !relayed && Routing.active? && !(clean_content.empty? && (message["attachments"] || []).empty?)
              Config.reload!
              return unless authorize_user(discord_user, discord_user_id, message, channel_id, message_id, agent_name, bot_token)

              authorized = true
              return if Routing.hand_off_message(
                agent_key: agent_key, bot_token: bot_token, bot_user_id: bot_user_id, message: message,
                requested: parse_inline_tags(clean_content)[:machine],
                place: is_thread ? :thread : (is_dm ? :dm : :channel), # rubocop:disable Style/NestedTernaryOperator
                verdict: { "mentioned" => mentioned, "is_reply_to_bot" => is_reply_to_bot,
                           "in_own_thread" => in_own_thread, "referenced_message" => referenced_message }
              )
            end

            attachment_paths = download_attachments(message, message_id, agent_key)
            clean_content = append_attachments(clean_content, attachment_paths)
            return if clean_content.empty? && attachment_paths.empty?

            reply_context = build_reply_context(referenced_message)
            parent_channel_id = is_thread ? channel_info&.dig("parent_id") || channel_id : channel_id
            channel_history = Api.fetch_channel_history(channel_id, message_id, token: bot_token, limit: is_thread ? 25 : 10)
            location = is_dm ? "DM" : (is_thread ? "thread" : "channel") # rubocop:disable Style/NestedTernaryOperator
            LOG.info "[Discord:#{agent_name}] Message from #{discord_user} in #{location} #{channel_id}: #{clean_content[0..100]}" if defined?(LOG)

            reload_projects!
            reload_agent_registry!
            reload_profiles! if defined?(reload_profiles!)
            Config.reload!
            return unless authorized || authorize_user(discord_user, discord_user_id, message, channel_id, message_id, agent_name, bot_token)

            tags = parse_inline_tags(clean_content)

            # [fork] or [fork:topic] — branch the conversation before dispatching
            if tags[:fork_branch]
              return handle_fork_branch(
                tags: tags, agent_key: agent_key, agent_name: agent_name, bot_token: bot_token,
                channel_id: channel_id, message_id: message_id, message: message,
                clean_content: clean_content, parent_channel_id: parent_channel_id,
                discord_user: discord_user, attachment_paths: attachment_paths,
                is_thread: is_thread
              )
            end

            project_key, project_config = resolve_project(tags[:project], parent_channel_id, agent_name, channel_id, message_id, bot_token)

            # Thread owners bypass intent checking ONLY when they're the sole agent in
            # the thread (1-on-1 with the human). If other agents have participated,
            # everyone goes through intent checking unless explicitly @mentioned.
            solo_thread_owner = in_own_thread && solo_in_thread?(channel_history, agent_key)
            if in_own_thread && defined?(LOG)
              LOG.info "[Discord:#{agent_name}] Own thread — #{solo_thread_owner ? "solo (bypassing intent)" : "multi-agent (intent check applies)"}"
            end

            route_dispatch(
              agent_key: agent_key, agent_name: agent_name, bot_token: bot_token, is_bot: is_bot,
              channel_id: channel_id, message_id: message_id, message: message,
              clean_content: clean_content, clean_content_for_prompt: tags[:clean_text],
              chat_mode: tags[:chat_mode], fresh: tags[:fresh], is_thread: is_thread, is_dm: is_dm,
              channel_info: channel_info, parent_channel_id: parent_channel_id,
              discord_user: discord_user, reply_context: reply_context,
              channel_history: channel_history, project_key: project_key,
              project_config: project_config, attachment_paths: attachment_paths,
              directly_addressed: mentioned || is_reply_to_bot || is_dm || solo_thread_owner
            )
          end

          private

          # Handle [fork] or [fork:topic] tag — create a branch thread and dispatch to it.
          # The branched thread starts unbound (no worktree) and inherits the parent's project.
          def handle_fork_branch(tags:, agent_key:, agent_name:, bot_token:, channel_id:, message_id:,
                                 message:, clean_content:, parent_channel_id:, discord_user:, attachment_paths:, is_thread:)
            topic = tags[:fork_branch] == true ? nil : tags[:fork_branch]

            # Resolve project from channel mapping (inherited, but not locked until implementation)
            project_key, _project_config, _mapping = Config.find_project_for_channel(parent_channel_id)

            # Create the branch thread
            thread = Branching.fork_conversation(
              source_channel_id: channel_id,
              source_message_id: message_id,
              source_message: nil, # Will be fetched by Branching
              source_is_thread: is_thread,
              parent_channel_id: parent_channel_id,
              topic: topic,
              agent_key: agent_key,
              agent_name: agent_name,
              bot_token: bot_token,
              project_key: project_key
            )

            unless thread
              LOG.error "[Discord:#{agent_name}] Failed to create fork branch" if defined?(LOG)
              Thread.new { Api.add_reaction(channel_id, message_id, "⚠️", token: bot_token) }
              return
            end

            branch_thread_id = thread["id"]
            LOG.info "[Discord:#{agent_name}] Forked to thread #{branch_thread_id}, dispatching there" if defined?(LOG)

            # Now dispatch to the new thread
            # Re-synthesize a message event as if it came from the new thread
            branch_message = message.dup
            branch_message["channel_id"] = branch_thread_id

            # Fetch fresh channel info for the new thread
            branch_channel_info = Api.fetch_channel_info(branch_thread_id, token: bot_token)

            # Build context for the branched thread (no prior history since it's new)
            branch_channel_history = ""

            # Resolve project again (same result, but for clarity)
            branch_project_key, branch_project_config = resolve_project(tags[:project], parent_channel_id, agent_name,
                                                                        branch_thread_id, message_id, bot_token)

            # Dispatch to the branch
            route_dispatch(
              agent_key: agent_key, agent_name: agent_name, bot_token: bot_token, is_bot: false,
              channel_id: branch_thread_id, message_id: message_id, message: branch_message,
              clean_content: clean_content, clean_content_for_prompt: tags[:clean_text],
              chat_mode: tags[:chat_mode], fresh: tags[:fresh], is_thread: true, is_dm: false,
              channel_info: branch_channel_info, parent_channel_id: parent_channel_id,
              discord_user: discord_user, reply_context: "",
              channel_history: branch_channel_history, project_key: branch_project_key,
              project_config: branch_project_config, attachment_paths: attachment_paths,
              directly_addressed: true # User explicitly forked to us
            )
          end

          # Check if the agent's Discord role was @mentioned in this message.
          # Discord role mentions use <@&ROLE_ID> syntax and populate mention_roles array.
          def role_mentioned?(message, content, agent_key)
            role_id = Config.role_id_for_agent(agent_key)
            return false unless role_id

            mention_roles = message["mention_roles"] || []
            mention_roles.any? { |r| r.to_s == role_id } ||
              content.match?(/<@&#{Regexp.escape(role_id)}>/)
          end

          # Check if another agent bot or a known human user is explicitly mentioned
          # in this message. When a user @mentions someone specific, thread participants
          # who weren't mentioned should stay silent — no intent check needed.
          def other_agent_mentioned?(mentions, content, agent_key)
            return true if remote_bot_mentioned?(mentions)

            mention_roles = []

            Gateway.each_bot do |key, info|
              next if key == agent_key
              next unless info[:user_id]

              return true if mentions.any? { |m| m["id"].to_s == info[:user_id].to_s } ||
                             content.match?(/<@!?#{Regexp.escape(info[:user_id].to_s)}>/)

              role_id = Config.role_id_for_agent(key)
              mention_roles << role_id if role_id
            end

            return true if mention_roles.any? { |rid| content.match?(/<@&#{Regexp.escape(rid)}>/) }

            # Also check human user_mappings — if a human was explicitly @mentioned,
            # thread participants should stand down (message directed at someone specific)
            Config.user_mappings.each_value do |discord_id|
              next unless discord_id

              return true if mentions.any? { |m| m["id"].to_s == discord_id.to_s } ||
                             content.match?(/<@!?#{Regexp.escape(discord_id.to_s)}>/)
            end

            false
          end

          # Any bot in the mentions array counts as another agent, even one this machine
          # has never heard of (agents run on different machines, each with its own roster).
          # Callers only get here when this bot wasn't mentioned, so self is never in the list.
          def remote_bot_mentioned?(mentions)
            mentions.any? { |m| m["bot"] }
          end

          def validate_cross_agent_dispatch(sender_agent_key, agent_key, mentioned, content, channel_id)
            return false unless mentioned

            if content.match?(/created\s+card\s+#?\d+/i) || content.match?(/assigned\s+.*card\s+#?\d+/i) || content.match?(/card\s+#?\d+.*assigned/i)
              sender_display = agent_display_name(sender_agent_key) || sender_agent_key.capitalize
              agent_display = agent_display_name(agent_key) || agent_key.capitalize
              LOG.info "[Discord:#{agent_display}] Ignoring cross-agent mention from #{sender_display} — card creation/assignment" if defined?(LOG)
              return false
            end

            depth_key = "discord-#{channel_id}"
            unless agent_dispatch_allowed?(depth_key)
              sender_display = agent_display_name(sender_agent_key) || sender_agent_key.capitalize
              agent_display = agent_display_name(agent_key) || agent_key.capitalize
              LOG.info "[Discord:#{agent_display}] Blocking cross-agent dispatch from #{sender_display} — depth limit reached" if defined?(LOG)
              return false
            end
            record_agent_dispatch(depth_key)
            true
          end

          def detect_reply_to_bot(message, channel_id, mentioned, bot_token, bot_user_id)
            is_reply_to_bot = false
            referenced_message = nil

            if message["message_reference"]
              ref_msg_id = message.dig("message_reference", "message_id")
              ref_channel = message.dig("message_reference", "channel_id") || channel_id
              if ref_msg_id
                referenced_message = Api.request(:get, "/channels/#{ref_channel}/messages/#{ref_msg_id}", token: bot_token)
                is_reply_to_bot = !mentioned && referenced_message && referenced_message.dig("author", "id") == bot_user_id
              end
            end

            [is_reply_to_bot, referenced_message]
          end

          def detect_channel_context(_message, channel_id, mentioned, is_reply_to_bot, bot_token, bot_user_id)
            channel_info = nil
            is_thread = false
            is_dm = false
            in_own_thread = false

            if !mentioned && !is_reply_to_bot
              channel_info = Api.fetch_channel_info(channel_id, token: bot_token)
              is_thread = channel_info && [11, 12].include?(channel_info["type"])
              is_dm = channel_info && channel_info["type"] == 1
              in_own_thread = is_thread && channel_info["owner_id"] == bot_user_id
            end

            [channel_info, is_thread, is_dm, in_own_thread]
          end

          def should_stand_down?(in_own_thread, mentioned, is_reply_to_bot, is_bot, agent_key, mentions, content)
            return false unless in_own_thread && !mentioned && !is_reply_to_bot && !is_bot

            other_bot_mentioned = remote_bot_mentioned?(mentions)
            unless other_bot_mentioned
              Gateway.each_bot do |key, info|
                next if key == agent_key
                next unless info[:user_id]
                next unless mentions.any? { |m| m["id"].to_s == info[:user_id].to_s } ||
                            content.match?(/<@!?#{Regexp.escape(info[:user_id].to_s)}>/)

                other_bot_mentioned = true
                break
              end
            end

            unless other_bot_mentioned
              Config.user_mappings.each_value do |discord_id|
                next unless mentions.any? { |m| m["id"].to_s == discord_id.to_s } ||
                            content.match?(/<@!?#{Regexp.escape(discord_id.to_s)}>/)

                other_bot_mentioned = true
                break
              end
            end

            if other_bot_mentioned
              agent_display = agent_display_name(agent_key) || agent_key.capitalize
              LOG.info "[Discord:#{agent_display}] Standing down in own thread — human directing message to another agent" if defined?(LOG)
            end

            other_bot_mentioned
          end

          # Check if this bot was previously mentioned in the thread (making it a participant).
          # Uses a small history fetch to avoid excessive API calls.
          def thread_participant?(channel_id, before_message_id, bot_user_id, bot_token)
            messages = Api.request(:get, "/channels/#{channel_id}/messages?before=#{before_message_id}&limit=50", token: bot_token)
            return false unless messages.is_a?(Array)

            bot_id_str = bot_user_id.to_s
            messages.any? do |msg|
              mentions = msg["mentions"] || []
              mentions.any? { |m| m["id"].to_s == bot_id_str } ||
                (msg["content"] || "").match?(/<@!?#{Regexp.escape(bot_id_str)}>/) ||
                msg.dig("author", "id").to_s == bot_id_str
            end
          rescue StandardError => e
            LOG.warn "[Discord] Failed to check thread participation: #{e.message}" if defined?(LOG)
            false
          end

          # Check if this agent is the only bot in the thread (1-on-1 with the human).
          # Uses the already-fetched channel_history to avoid extra API calls.
          # channel_history is a formatted string ("Username: message\n...") from fetch_channel_history,
          # with bot authors tagged "Username [bot]: ". Any bot other than us counts, including
          # agents running on another machine that this one doesn't know about.
          def solo_in_thread?(channel_history, agent_key)
            return true unless channel_history.is_a?(String) && !channel_history.empty?

            own_username = Gateway.bot_username(agent_key)

            channel_history.split("\n").none? do |line|
              author = line[/\A(.+?) \[bot\]: /, 1]
              author && author != own_username
            end
          end

          def prepare_content(content, bot_user_id)
            content.gsub(/<@!?#{bot_user_id}>/, "").strip
          end

          def append_attachments(clean_content, attachment_paths)
            return clean_content if attachment_paths.empty?

            clean_content += "\n\n" unless clean_content.empty?
            clean_content + attachment_paths.join("\n")
          end

          def download_attachments(message, message_id, agent_key)
            attachments = message["attachments"] || []
            paths = []
            agent_display = agent_display_name(agent_key) || agent_key.capitalize

            attachments.each_with_index do |att, index|
              url = att["url"]
              filename = att["filename"]
              content_type = att["content_type"] || ""
              next unless content_type.start_with?("image/")

              temp_dir = File.join(Delivery::BRAINIAC_DIR_PATH, "tmp", "discord", "attachments")
              FileUtils.mkdir_p(temp_dir)
              temp_path = File.join(temp_dir, "#{message_id}-#{index + 1}-#{File.basename(filename.to_s)}")

              begin
                uri = URI(url)
                http = Net::HTTP.new(uri.host, uri.port)
                http.use_ssl = true
                response = http.get(uri.path + (uri.query ? "?#{uri.query}" : ""))

                if response.code.to_i == 200
                  File.binwrite(temp_path, response.body)
                  paths << temp_path
                  LOG.info "[Discord:#{agent_display}] Downloaded attachment: #{filename} (#{content_type})" if defined?(LOG)
                elsif defined?(LOG)
                  LOG.warn "[Discord:#{agent_display}] Failed to download attachment #{filename}: HTTP #{response.code}"
                end
              rescue StandardError => e
                LOG.error "[Discord:#{agent_display}] Error downloading attachment #{filename}: #{e.message}" if defined?(LOG)
              end
            end
            paths
          end

          def build_reply_context(referenced_message)
            return "" unless referenced_message && referenced_message["content"]

            ref_author = referenced_message.dig("author", "username") || "unknown"
            ref_text = referenced_message["content"].strip
            return "" if ref_text.empty?

            "**Replying to #{ref_author}:**\n> #{ref_text}\n\n"
          end

          def ensure_channel_info(channel_info, is_thread, is_dm, channel_id, bot_token)
            return [channel_info, is_thread, is_dm] if channel_info

            channel_info = Api.fetch_channel_info(channel_id, token: bot_token)
            is_thread = channel_info && [11, 12].include?(channel_info["type"])
            is_dm = channel_info && channel_info["type"] == 1
            [channel_info, is_thread, is_dm]
          end

          def authorize_user(discord_user, discord_user_id, message, channel_id, message_id, agent_name, bot_token)
            authorized_users = Config.authorized_user_ids
            authorized_roles = Config.authorized_role_ids

            return true if authorized_users.empty? && authorized_roles.empty?

            user_authorized = authorized_users.include?(discord_user_id)
            member_roles = message.dig("member", "roles") || []

            if member_roles.empty? && message["guild_id"]
              guild_member = Api.fetch_guild_member(message["guild_id"], discord_user_id, token: bot_token)
              member_roles = guild_member["roles"] || [] if guild_member
            end

            role_authorized = member_roles.intersect?(authorized_roles)

            unless user_authorized || role_authorized
              if defined?(LOG)
                LOG.info "[Discord:#{agent_name}] Unauthorized user #{discord_user} (#{discord_user_id}), roles: #{member_roles.inspect}"
              end
              Api.add_reaction(channel_id, message_id, "🚫", token: bot_token)
              return false
            end

            true
          end

          def resolve_project(inline_project_key, parent_channel_id, agent_name, channel_id, message_id, bot_token)
            if inline_project_key && PROJECTS.key?(inline_project_key)
              project_key = inline_project_key
              project_config = PROJECTS[inline_project_key]
              LOG.info "[Discord:#{agent_name}] Using inline project: #{project_key} (#{project_config["repo_path"]})" if defined?(LOG)
            else
              if inline_project_key && !PROJECTS.key?(inline_project_key)
                if defined?(LOG)
                  LOG.warn "[Discord:#{agent_name}] Unknown inline project '#{inline_project_key}', " \
                           "falling back to channel mapping. Available: #{PROJECTS.keys.join(", ")}"
                end
                Thread.new { Api.add_reaction(channel_id, message_id, "⚠️", token: bot_token) }
              end
              project_key, project_config, _mapping = Config.find_project_for_channel(parent_channel_id)
              if project_key
                LOG.info "[Discord:#{agent_name}] Using channel-mapped project: #{project_key}" if defined?(LOG)
              elsif defined?(LOG)
                LOG.info "[Discord:#{agent_name}] No project context (no inline tag or channel mapping)"
              end
            end
            [project_key, project_config]
          end

          def route_dispatch(agent_key:, agent_name:, bot_token:, is_bot:, channel_id:, message_id:, message:,
                             clean_content:, clean_content_for_prompt:, chat_mode:, is_thread:, is_dm:, channel_info:, parent_channel_id:, discord_user:, reply_context:, channel_history:, project_key:, project_config:, attachment_paths:, fresh: false,
                             directly_addressed: false)
            session_key = "discord-#{agent_key}-#{channel_id}-#{message_id}"
            supersede_key = "discord-#{agent_key}-#{channel_id}"
            if session_active?(session_key)
              Api.add_reaction(channel_id, message_id, "⏳", token: bot_token)
              return
            end
            handle_supersede(is_bot, supersede_key, discord_user, agent_name, bot_token)

            # If an agent is still running (in supersede window), queue the message
            # for mid-session context injection instead of spawning a second agent.
            unless is_bot
              active = find_supersedable_session(supersede_key)
              if active
                queue_pending_message(supersede_key, discord_user, clean_content, attachment_paths)
                Thread.new { Api.add_reaction(channel_id, message_id, "📎", token: bot_token) }
                LOG.info "[Discord:#{agent_name}] Queued follow-up from #{discord_user} for active session #{active[:session_key]}" if defined?(LOG)
                return
              end
            end

            if !directly_addressed && intent_skip?(clean_content, agent_name: agent_name, source: :discord,
                                                                  channel: "Discord #{is_thread ? "thread" : "channel"}", context: channel_history)
              LOG.info "[Discord:#{agent_name}] Intent skip — not dispatching for: #{clean_content[0..80]}" if defined?(LOG)
              return
            end

            Thread.new do
              Api.remove_reaction(channel_id, message_id, "🛑", token: bot_token)
              Api.add_reaction(channel_id, message_id, "👀", token: bot_token)
            end

            begin
              project_context = build_project_context(project_key, project_config, agent_name)

              dispatch_session(
                agent_key: agent_key, agent_name: agent_name, bot_token: bot_token,
                channel_id: channel_id, message_id: message_id, message: message,
                clean_content: clean_content, clean_content_for_prompt: clean_content_for_prompt,
                chat_mode: chat_mode, fresh: fresh, is_thread: is_thread, is_dm: is_dm,
                channel_info: channel_info, parent_channel_id: parent_channel_id,
                discord_user: discord_user, reply_context: reply_context,
                channel_history: channel_history, project_key: project_key,
                project_config: project_config, project_context: project_context,
                session_key: session_key, supersede_key: supersede_key,
                attachment_paths: attachment_paths, is_bot: is_bot
              )
            rescue StandardError => e
              LOG.error "[Discord:#{agent_name}] Dispatch failed: #{e.message}\n#{e.backtrace.first(5).join("\n")}" if defined?(LOG)
              Thread.new do
                Api.remove_reaction(channel_id, message_id, "👀", token: bot_token)
                Api.add_reaction(channel_id, message_id, "❌", token: bot_token)
              end
              error_msg = "⚠️ Something went wrong while preparing your request:\n```\n#{e.message.lines.first(3).join.strip}\n```"
              Api.send_message(channel_id, error_msg, token: bot_token, reply_to: message_id)
            end
          end

          def handle_supersede(is_bot, supersede_key, discord_user, agent_name, bot_token)
            return if is_bot

            prev = find_supersedable_session(supersede_key)
            return unless prev

            if defined?(LOG)
              LOG.info "[Discord:#{agent_name}] Superseding previous session #{prev[:session_key]} (pid: #{prev[:pid]}) for follow-up from #{discord_user}"
            end
            kill_session(prev[:session_key])
            if prev[:message_id] && prev[:channel_id]
              Thread.new do
                Api.remove_reaction(prev[:channel_id], prev[:message_id], "👀", token: bot_token)
                Api.add_reaction(prev[:channel_id], prev[:message_id], "❌", token: bot_token)
              end
            end
            (prev[:draft_files] || []).each { |f| FileUtils.rm_f(f) }
          end

          def queue_pending_message(supersede_key, discord_user, content, attachment_paths)
            FileUtils.mkdir_p(Delivery::PENDING_DIR)
            safe_key = supersede_key.gsub(/[^a-zA-Z0-9-]/, "_")
            timestamp = Time.now.strftime("%Y%m%d-%H%M%S-%L")
            pending_file = File.join(Delivery::PENDING_DIR, "#{safe_key}-#{timestamp}.json")
            payload = {
              user: discord_user,
              content: content,
              timestamp: Time.now.iso8601,
              attachments: attachment_paths || []
            }
            File.write(pending_file, JSON.pretty_generate(payload))
          end

          def pending_messages_for(supersede_key)
            safe_key = supersede_key.gsub(/[^a-zA-Z0-9-]/, "_")
            pattern = File.join(Delivery::PENDING_DIR, "#{safe_key}-*.json")
            files = Dir.glob(pattern)
            messages = files.filter_map do |f|
              JSON.parse(File.read(f))
            rescue JSON::ParserError
              nil
            end
            [messages, files]
          end

          def clear_pending_messages(supersede_key)
            _, files = pending_messages_for(supersede_key)
            files.each { |f| FileUtils.rm_f(f) }
          end

          def build_project_context(project_key, project_config, agent_name)
            if project_config
              repo_path = project_config["repo_path"]
              debounced_repo_fetch(repo_path)
              default_branch = get_default_branch(repo_path)
              lines = ["## Project Context", "Project: #{project_key}", "Source directory: `#{repo_path}`",
                       "Default branch: `#{default_branch}`"]
              lines << "GitHub: #{project_config["github_repo"]}" if project_config["github_repo"]
              lines << ""
              lines << "This is the project's source code directory. When asked to modify, inspect, or work on this project, " \
                       "go directly to `#{repo_path}` — there is no need to search for it."
              lines << ""
              lines << "### All registered projects"
              PROJECTS.each { |key, cfg| lines << "- **#{key}**: `#{cfg["repo_path"]}`" }
              LOG.info "[Discord:#{agent_name}] Built project context for #{project_key} (#{repo_path})" if defined?(LOG)
            else
              lines = ["## Project Context", "No specific project mapped to this channel.", "",
                       "### Registered projects (use `[project:name]` to target one)"]
              PROJECTS.each { |key, cfg| lines << "- **#{key}**: `#{cfg["repo_path"]}`" }
              LOG.info "[Discord:#{agent_name}] No project context - showing available projects" if defined?(LOG)
            end
            lines.join("\n")
          end

          def dispatch_session(agent_key:, agent_name:, bot_token:, channel_id:, message_id:, message:,
                               clean_content:, clean_content_for_prompt:, chat_mode:, is_thread:, is_dm:, channel_info:, parent_channel_id:, discord_user:, reply_context:, channel_history:, project_key:, project_config:, project_context:, session_key:, supersede_key:, attachment_paths:, is_bot:, fresh: false)
            timestamp = Time.now.strftime("%Y%m%d-%H%M%S")
            response_dir = File.join(Delivery::BRAINIAC_DIR_PATH, "tmp")
            response_basename = "discord-response-#{timestamp}-#{agent_key}-#{message_id}"
            response_file = File.join(Delivery::DRAFT_DIR, "#{response_basename}.md")

            root_message = Api.find_root_message(message, channel_id, bot_token)
            card_id = is_thread ? "discord-#{parent_channel_id}-#{channel_id}" : "discord-#{channel_id}-#{root_message[:id]}"
            thread_root_context = build_thread_root_context(is_thread, root_message, parent_channel_id, channel_id, bot_token)
            brain_context = build_brain_context(agent_name: agent_name, card_title: clean_content, comment_body: clean_content)

            should_resume, thread_worktree_path, thread_cli_provider, thread_model, thread_effort, thread_map_key = manage_worktree(
              agent_key: agent_key, agent_name: agent_name, channel_id: channel_id, message_id: message_id,
              is_thread: is_thread, is_dm: is_dm, project_config: project_config, clean_content: clean_content,
              chat_mode: chat_mode, bot_token: bot_token
            )

            # [fresh] tag forces a new session — skip resume even if viable
            if fresh && should_resume
              should_resume = false
              LOG.info "[Discord:#{agent_name}] [fresh] tag — forcing new session instead of resuming" if defined?(LOG)
            end

            # [fresh] memory refresh: before starting the new session, spawn a quick agent
            # to review the full thread history and update memory
            if fresh && is_thread
              refresh_memory_from_thread(
                agent_key: agent_key, agent_name: agent_name, bot_token: bot_token,
                channel_id: channel_id, message_id: message_id, card_id: card_id,
                project_config: project_config, cli_provider_override: thread_cli_provider,
                work_dir: thread_worktree_path || (project_config ? project_config["repo_path"] : Dir.pwd),
                timestamp: timestamp, response_dir: response_dir
              )
            end

            # Resolve CLI overrides and work_dir BEFORE building the prompt so we can determine
            # whether resume will actually work. This prevents sending a lean prompt when
            # the CLI won't actually have session state.
            work_dir = chat_mode_fallback(agent_key, agent_name, message_id, chat_mode, thread_worktree_path) ||
                       (project_config ? project_config["repo_path"] : Dir.pwd)
            model, effort, cli_provider_override = resolve_overrides(
              clean_content, project_config, thread_model, thread_effort, thread_cli_provider
            )
            resolved = resolve_project_cli_config(project_config || DEFAULT_PROJECT,
                                                  cli_provider_override: cli_provider_override, agent_name: agent_name)

            # Convert should_resume to the actual flag/symbol. If resolve_resume returns false,
            # we know the CLI won't actually resume, so we shouldn't send a lean prompt.
            actual_resume = should_resume ? resolve_resume(true, resolved, work_dir) : false
            use_lean_prompt = actual_resume && thread_worktree_path

            prompt = build_prompt(
              should_resume: use_lean_prompt, thread_worktree_path: thread_worktree_path,
              clean_content_for_prompt: clean_content_for_prompt,
              discord_user: discord_user, channel_name: channel_info&.dig("name") || channel_id, reply_context: reply_context,
              channel_history: channel_history, thread_root_context: thread_root_context,
              project_context: project_context, response_file: response_file, card_id: card_id,
              brain_context: brain_context, agent_name: agent_name, supersede_key: supersede_key
            )
            # Discord spawns its own process, so fill core's per-provider Subagents slot here
            # (run_agent does it for every other channel).
            if defined?(fill_subagent_prompt)
              prompt = fill_subagent_prompt(prompt, resolved, model: model || resolved["agent_model"])
            end

            prompt_file = File.join(response_dir, "discord-prompt-#{timestamp}-#{agent_key}-#{message_id}.md")
            File.write(prompt_file, prompt)

            persist_overrides(thread_map_key, clean_content, project_config,
                              cli_provider: cli_provider_override, model: model, effort: effort,
                              prev_cli_provider: thread_cli_provider, prev_model: thread_model, prev_effort: thread_effort)

            meta_file = File.join(Delivery::DRAFT_DIR, "#{response_basename}.meta.json")
            write_meta(meta_file,
                       channel_id: channel_id, message_id: message_id, agent_key: agent_key,
                       agent_name: agent_name, is_dm: is_dm, is_thread: is_thread,
                       clean_content: clean_content,
                       explicit_model: explicit_model_tag?(clean_content, project_config, cli_provider_override: cli_provider_override) ? model : nil,
                       explicit_effort: clean_content.match?(/\[effort:\w+\]/i) ? effort : nil)

            spawn_agent(
              agent_key: agent_key, agent_name: agent_name, bot_token: bot_token,
              channel_id: channel_id, message_id: message_id, discord_user: discord_user,
              work_dir: work_dir, prompt_file: prompt_file, response_file: response_file,
              meta_file: meta_file, model: model, effort: effort, actual_resume: actual_resume,
              resolved: resolved, project_config: project_config,
              session_key: session_key, supersede_key: supersede_key,
              attachment_paths: attachment_paths, timestamp: timestamp, response_dir: response_dir,
              profile: resolve_thread_profile(thread_map_key, clean_content),
              explicit_model: explicit_model_tag?(clean_content, project_config, cli_provider_override: cli_provider_override),
              title: clean_content
            )
          end

          def build_thread_root_context(is_thread, root_message, parent_channel_id, channel_id, bot_token)
            return "" unless is_thread

            root_content = root_message[:content]
            root_author = root_message[:author]

            if root_content.nil? || root_content.empty?
              parent_msg = Api.fetch_message(parent_channel_id, channel_id, token: bot_token, log_errors: false)
              if parent_msg && parent_msg["content"] && !parent_msg["content"].strip.empty?
                root_content = parent_msg["content"].strip
                root_author = parent_msg.dig("author", "username") || "unknown"
              end
            end

            return "" unless root_content && !root_content.empty?

            "### Original Message (thread starter)\n#{root_author || "unknown"}: #{root_content}\n\n"
          end

          def chat_mode_fallback(agent_key, agent_name, message_id, chat_mode, thread_worktree_path)
            return thread_worktree_path unless chat_mode && !thread_worktree_path

            chat_tmp_dir = File.join(Delivery::BRAINIAC_DIR_PATH, "tmp", "chat", "#{agent_key}-#{message_id}")
            FileUtils.mkdir_p(chat_tmp_dir)
            LOG.info "[Discord:#{agent_name}] Chat mode fallback tmp dir at #{chat_tmp_dir}" if defined?(LOG)
            chat_tmp_dir
          end

          def resolve_overrides(clean_content, project_config, thread_model, thread_effort, thread_cli_provider)
            inline_cli = detect_cli_provider(text: clean_content)
            cli_provider = inline_cli || thread_cli_provider
            has_explicit_model = explicit_model_tag?(clean_content, project_config, cli_provider_override: cli_provider)

            # The stored model is a resolved ID from the previous provider's model map, so it
            # means nothing to a different provider. Drop it on a switch and fall back to the
            # new provider's default (unless this message also carries a model tag).
            # Effort is kept: it's generic and gets clamped per provider anyway.
            thread_model = nil if provider_switched?(inline_cli, thread_cli_provider)
            has_explicit_effort = clean_content.match?(/\[effort:\w+\]/i)

            model = if has_explicit_model
                      detect_model(project_config, text: clean_content, cli_provider_override: cli_provider)
                    elsif thread_model
                      thread_model
                    else
                      project_config ? detect_model(project_config, text: clean_content, cli_provider_override: cli_provider) : nil
                    end

            effort = if has_explicit_effort
                       detect_effort(project_config, text: clean_content, cli_provider_override: cli_provider)
                     elsif thread_effort
                       thread_effort
                     else
                       project_config ? detect_effort(project_config, text: clean_content, cli_provider_override: cli_provider) : nil
                     end

            [model, effort, cli_provider]
          end

          def provider_switched?(inline_cli, prev_cli_provider)
            !inline_cli.nil? && inline_cli != prev_cli_provider
          end

          # Persist inline overrides to the thread map (and work item map if a work item exists).
          # Only writes when a new inline tag was detected (differs from previously stored values).
          def persist_overrides(thread_map_key, clean_content, project_config,
                                cli_provider:, model:, effort:,
                                prev_cli_provider:, prev_model:, prev_effort:)
            return unless thread_map_key

            inline_cli = detect_cli_provider(text: clean_content)
            inline_model = explicit_model_tag?(clean_content, project_config, cli_provider_override: cli_provider) ? model : nil
            inline_effort = clean_content.match?(/\[effort:\w+\]/i) ? effort : nil

            return unless inline_cli || inline_model || inline_effort

            changed = (inline_cli && inline_cli != prev_cli_provider) ||
                      (inline_model && inline_model != prev_model) ||
                      (inline_effort && inline_effort != prev_effort)
            return unless changed

            # Update thread map entry with new overrides
            Config.thread_map_mutex.synchronize do
              map = Config.load_thread_map
              entry = map[thread_map_key]
              if entry
                entry["cli_provider"] = cli_provider if inline_cli
                # Clear the old provider's model on a switch so it can't resurface later
                entry["model"] = inline_model if inline_model || provider_switched?(inline_cli, prev_cli_provider)
                entry["effort"] = effort if inline_effort
                Config.save_thread_map(map)
              end
            end

            # Also persist to core work item map (if a work item exists for this branch)
            branch = Config.thread_map_mutex.synchronize do
              Config.load_thread_map.dig(thread_map_key, "branch")
            end
            if branch && defined?(resolve_work_item_overrides)
              resolve_work_item_overrides(
                branch: branch,
                inline_cli_provider: inline_cli,
                inline_model: inline_model,
                inline_effort: inline_effort
              )
            end

            return unless defined?(LOG)

            LOG.info "[Discord] Persisted overrides for #{thread_map_key}: " \
                     "cli=#{cli_provider}, model=#{model}, effort=#{effort}"
          end

          # Resolve the profile ([profile:X]/[p:X]) for this dispatch and make it sticky.
          #
          # An inline tag wins and is saved on the thread map entry (and the core work item),
          # so later untagged replies in the same thread keep running on that profile until a
          # different [p:X] replaces it. Without a tag, the stored thread profile is used, then
          # the work item's (e.g. set from a Fizzy card). nil means the default profile.
          # Unknown profile names are passed through (core ignores them with a warning) but
          # never saved, so a typo can't pin the thread to a nonexistent profile.
          def resolve_thread_profile(thread_map_key, clean_content)
            inline = parse_inline_tags(clean_content)[:profile]
            return inline unless thread_map_key

            if inline
              persist_thread_profile(thread_map_key, inline) if !defined?(profile_entry) || profile_entry(inline)
              return inline
            end

            entry = Config.thread_map_mutex.synchronize { Config.load_thread_map[thread_map_key] }
            return nil unless entry

            entry["profile"] || work_item_profile_for(entry["branch"])
          end

          def persist_thread_profile(thread_map_key, profile)
            branch = Config.thread_map_mutex.synchronize do
              map = Config.load_thread_map
              entry = map[thread_map_key]
              next nil unless entry

              if entry["profile"] != profile
                entry["profile"] = profile
                Config.save_thread_map(map)
                LOG.info "[Discord] Persisted profile for #{thread_map_key}: #{profile}" if defined?(LOG)
              end
              entry["branch"]
            end

            return unless branch && defined?(update_work_item_overrides) &&
                          method(:update_work_item_overrides).parameters.any? { |t, n| t == :key && n == :profile }

            update_work_item_overrides(branch: branch, profile: profile)
          end

          def work_item_profile_for(branch)
            return nil unless branch && defined?(work_item_overrides_for)

            work_item_overrides_for(branch: branch)["profile"]
          end

          def explicit_model_tag?(clean_content, project_config, cli_provider_override: nil)
            return false unless project_config

            allowed_models = resolve_project_cli_config(project_config, cli_provider_override: cli_provider_override)["allowed_models"] || {}
            model_tag_match = clean_content.match(/\[(\w+)\]/i)
            model_tag_match && allowed_models.key?(model_tag_match[1].downcase)
          end

          def write_meta(meta_file, channel_id:, message_id:, agent_key:, agent_name:, is_dm:, is_thread:,
                         clean_content:, explicit_model:, explicit_effort:)
            File.write(meta_file, JSON.pretty_generate({
                                                         channel_id: channel_id, message_id: message_id,
                                                         agent_key: agent_key, agent_name: agent_name,
                                                         is_dm: is_dm, is_thread: is_thread,
                                                         clean_content: clean_content[0..80],
                                                         cli_provider: detect_cli_provider(text: clean_content),
                                                         model: explicit_model, effort: explicit_effort,
                                                         machine: Routing.machine,
                                                         created_at: Time.now.iso8601
                                                       }))
          end

          def manage_worktree(agent_key:, agent_name:, channel_id:, message_id:, is_thread:, is_dm:, project_config:, clean_content:, chat_mode:,
                              bot_token:)
            should_resume = false
            thread_worktree_path = nil
            thread_cli_provider = nil
            thread_model = nil
            thread_effort = nil

            # Pre-create thread for channel messages with a project
            pre_created_thread_id = nil
            if !is_thread && !is_dm && project_config
              pre_created_thread_id = pre_create_thread(agent_key, agent_name, channel_id, message_id, clean_content, bot_token)
            end

            effective_thread_id = is_thread ? channel_id : pre_created_thread_id
            thread_map_key = "#{agent_key}:#{effective_thread_id}" if effective_thread_id

            if project_config && thread_map_key
              thread_map = Config.thread_map_mutex.synchronize { Config.load_thread_map }
              existing = thread_map[thread_map_key]

              if existing && (existing["chat_mode"] || (existing["worktree"] && File.directory?(existing["worktree"])))
                thread_worktree_path = existing["worktree"]
                thread_cli_provider = existing["cli_provider"]
                thread_model = existing["model"]
                thread_effort = existing["effort"]
                chat_mode = true if existing["chat_mode"]
                should_resume = thread_resume?(project_config, clean_content, thread_cli_provider, agent_name)
                label = existing["chat_mode"] ? "chat mode tmp dir" : "thread worktree"
                LOG.info "[Discord:#{agent_name}] Reusing #{label} at #{thread_worktree_path} (resume: #{should_resume})" if defined?(LOG)
              elsif chat_mode
                LOG.info "[Discord:#{agent_name}] Chat mode — skipping worktree creation" if defined?(LOG)
              else
                thread_worktree_path, thread_cli_provider, thread_model, thread_effort =
                  create_thread_worktree(agent_key, agent_name, effective_thread_id, project_config, clean_content, existing)
                save_thread_map_entry(thread_map_key, thread_worktree_path,
                                      branch: "discord-#{agent_key}-#{effective_thread_id[-8..]}",
                                      project_config: project_config, effective_thread_id: effective_thread_id,
                                      cli_provider: thread_cli_provider, model: thread_model, effort: thread_effort)
              end
            end

            # Chat mode: create tmp dir if no worktree yet
            if chat_mode && !thread_worktree_path && thread_map_key
              thread_worktree_path, thread_cli_provider, thread_model, thread_effort =
                create_chat_mode_dir(agent_key, agent_name, effective_thread_id, project_config, clean_content, thread_map_key)
            end

            [should_resume, thread_worktree_path, thread_cli_provider, thread_model, thread_effort, thread_map_key]
          end

          def pre_create_thread(agent_key, agent_name, channel_id, message_id, clean_content, bot_token)
            display_name = agent_display_name(agent_key)
            thread = Api.create_thread(channel_id, message_id, name: "#{display_name}: #{clean_content[0..80]}", token: bot_token)

            unless thread && thread["id"]
              LOG.warn "[Discord:#{agent_name}] Failed to pre-create thread — will run without worktree isolation" if defined?(LOG)
              return nil
            end

            thread_id = thread["id"]
            Delivery.shared_threads_mutex.synchronize { Delivery.shared_threads[message_id] = thread_id }

            parent_depth_key = "discord-#{channel_id}"
            thread_depth_key = "discord-#{thread_id}"
            parent_info = AGENT_DISPATCH_DEPTH[parent_depth_key]
            if parent_info
              AGENT_DISPATCH_DEPTH[thread_depth_key] = { count: 0, last_human_at: parent_info[:last_human_at] }
            else
              record_human_comment(thread_depth_key)
            end

            LOG.info "[Discord:#{agent_name}] Pre-created thread #{thread_id} for worktree isolation" if defined?(LOG)
            thread_id
          end

          def thread_resume?(project_config, clean_content, thread_cli_provider, agent_name)
            effective_provider = detect_cli_provider(text: clean_content) || thread_cli_provider
            resume_viable?(project_config: project_config, cli_provider: effective_provider, agent_name: agent_name)
          end

          def detect_thread_overrides(project_config, clean_content, fallback_cli: nil, fallback_model: nil, fallback_effort: nil)
            cli = detect_cli_provider(text: clean_content) || fallback_cli
            model = (project_config ? detect_model(project_config, text: clean_content) : nil) || fallback_model
            effort = (project_config ? detect_effort(project_config, text: clean_content) : nil) || fallback_effort
            [cli, model, effort]
          end

          def create_thread_worktree(agent_key, agent_name, effective_thread_id, project_config, clean_content, existing)
            repo_path = project_config["repo_path"]
            branch = "discord-#{agent_key}-#{effective_thread_id[-8..]}"

            debounced_repo_fetch(repo_path)
            worktree_path = create_or_reuse_worktree(repo_path: repo_path, branch: branch, **moved_thread_base(repo_path, branch))

            # Register a work item so brainiac-github can route PR comments/reviews back
            # to the agent that actually owns this Discord thread's worktree. Without this,
            # PRs created from a conversational session have no work item and comments
            # fall back to the project's default agent.
            project_key = PROJECTS.find { |_k, v| v == project_config }&.first
            register_work_item(branch: branch, worktree: worktree_path, project: project_key, agent: agent_name)

            cli, model, effort = detect_thread_overrides(
              project_config, clean_content,
              fallback_cli: existing&.dig("cli_provider"),
              fallback_model: existing&.dig("model"),
              fallback_effort: existing&.dig("effort")
            )

            LOG.info "[Discord:#{agent_name}] Created thread worktree at #{worktree_path}" if defined?(LOG)
            [worktree_path, cli, model, effort]
          end

          # Multi-machine: a thread moved here from another machine already has its
          # branch on the remote. Start from what that machine pushed, not from the
          # default branch.
          def moved_thread_base(repo_path, branch)
            return {} unless Routing.active?

            pushed = system("git", "rev-parse", "--verify", "--quiet", "origin/#{branch}^{commit}",
                            chdir: repo_path, out: File::NULL, err: File::NULL)
            pushed ? { base_ref: "origin/#{branch}" } : {}
          rescue StandardError
            {}
          end

          def create_chat_mode_dir(agent_key, agent_name, effective_thread_id, project_config, clean_content, thread_map_key)
            chat_tmp_dir = File.join(Delivery::BRAINIAC_DIR_PATH, "tmp", "chat", "#{agent_key}-#{effective_thread_id}")
            FileUtils.mkdir_p(chat_tmp_dir)

            cli, model, effort = detect_thread_overrides(project_config, clean_content)

            save_thread_map_entry(thread_map_key, chat_tmp_dir,
                                  chat_mode: true, project_config: project_config,
                                  effective_thread_id: effective_thread_id,
                                  cli_provider: cli, model: model, effort: effort)

            LOG.info "[Discord:#{agent_name}] Created chat mode tmp dir at #{chat_tmp_dir}" if defined?(LOG)
            [chat_tmp_dir, cli, model, effort]
          end

          def save_thread_map_entry(thread_map_key, worktree_path, project_config:, effective_thread_id:,
                                    cli_provider: nil, model: nil, effort: nil, branch: nil, chat_mode: false)
            Config.thread_map_mutex.synchronize do
              map = Config.load_thread_map
              entry = { "worktree" => worktree_path,
                        "project" => PROJECTS.find { |_k, v| v == project_config }&.first,
                        "channel_id" => effective_thread_id, "cli_provider" => cli_provider,
                        "model" => model, "effort" => effort, "created_at" => Time.now.iso8601 }
              entry["branch"] = branch if branch
              entry["chat_mode"] = true if chat_mode
              # Keep a sticky profile when an entry is rebuilt (e.g. its worktree was recreated).
              entry["profile"] = map.dig(thread_map_key, "profile") if map.dig(thread_map_key, "profile")
              map[thread_map_key] = entry
              Config.save_thread_map(map)
            end
            # Multi-machine: this thread's worktree lives here now, so its follow-ups should too.
            Routing.claim_thread(thread_map_key.split(":", 2).first, effective_thread_id)
          end

          def build_prompt(should_resume:, thread_worktree_path:, clean_content_for_prompt:,
                           discord_user:, channel_name:, reply_context:, channel_history:, thread_root_context:,
                           project_context:, response_file:, card_id:, brain_context:, agent_name:, supersede_key: nil)
            if should_resume && thread_worktree_path
              return Brainiac::Plugins::Discord::Prompts.render_resume(
                message_body: clean_content_for_prompt, discord_user: discord_user,
                response_file: response_file, agent_name: agent_name, card_id: card_id
              )
            end

            safe_key = supersede_key&.gsub(/[^a-zA-Z0-9-]/, "_") || "unknown"
            pending_glob = File.join(Delivery::PENDING_DIR, "#{safe_key}-*.json")

            template_vars = {
              "DISCORD_USER" => discord_user, "CHANNEL_NAME" => channel_name,
              "MESSAGE_BODY" => clean_content_for_prompt, "REPLY_CONTEXT" => reply_context,
              "CHANNEL_HISTORY" => channel_history, "THREAD_ROOT_CONTEXT" => thread_root_context,
              "PROJECT_CONTEXT" => project_context, "RESPONSE_FILE" => response_file,
              "COMMENT_CREATOR" => discord_user, "DISCORD_MENTION_ROSTER" => Api.mention_roster,
              "PENDING_MESSAGES_GLOB" => pending_glob
            }

            template_vars["CARD_ID"] = card_id
            render_prompt(Prompts::SITUATION, template_vars,
                          brain_context: brain_context, agent_name: agent_name, channel: :discord)
          end

          def spawn_agent(agent_key:, agent_name:, bot_token:, channel_id:, message_id:, discord_user:,
                          work_dir:, prompt_file:, response_file:, meta_file:, model:, effort:,
                          actual_resume:, resolved:, project_config:,
                          session_key:, supersede_key:, attachment_paths:, timestamp:, response_dir:, profile: nil,
                          explicit_model: nil, title: nil)
            agent_config_name = agent_key.downcase.gsub(/[^a-z0-9-]/, "-")
            log_file = File.join(response_dir, "discord-agent-#{timestamp}-#{agent_key}-#{message_id}.log")

            cmd = build_agent_cmd(resolved, agent_config_name: agent_config_name, model: model, effort: effort,
                                            prompt_file: prompt_file, resume: actual_resume)

            resume_note = actual_resume ? ", resuming" : ""
            if defined?(LOG)
              LOG.info "[Discord:#{agent_name}] Dispatching for #{discord_user} " \
                       "(model: #{model || "default"}, effort: #{effort || "default"}, cli: #{resolved["agent_cli"]}#{resume_note}), tail -f #{log_file}"
            end
            LOG.info "[Discord:#{agent_name}] Command: #{cmd.join(" ")}" if defined?(LOG)

            spawn_env = {}
            agent_env = agent_env_for(agent_name)
            # Profile env (named bundle, e.g. an alternate kiro-cli account via
            # XDG_DATA_HOME). An explicitly-requested [profile:X] wins over agent
            # env; the default profile is only a fallback. See core profiles.rb.
            agent_env = profile_spawn_env(agent_env, profile) if defined?(profile_spawn_env)
            # The *effective* profile name that actually ran (explicit if valid,
            # else the default profile) — recorded in durable history so the
            # monitor can show which account/profile the session used.
            effective_profile = defined?(effective_profile_name) ? effective_profile_name(profile) : profile
            unless agent_env.empty?
              spawn_env.merge!(agent_env)
              LOG.info "[Discord:#{agent_name}] Injecting #{agent_env.size} env var(s): #{agent_env.keys.join(", ")}" if defined?(LOG)
            end

            # Inject a GitHub App token so `gh`/`git` run as the agent's own bot
            # identity (e.g. galen[bot]) instead of the host machine's personal
            # `gh auth`. Without this, `gh pr create` in the prompt would open PRs
            # under whoever is logged in on the box. No-op if the github plugin
            # isn't loaded or the agent has no app configured.
            gh_env = github_agent_token_env(agent_name, project_config)
            unless gh_env.empty?
              spawn_env.merge!(gh_env)
              LOG.info "[Discord:#{agent_name}] Injecting GitHub App token (GH_TOKEN) for bot identity" if defined?(LOG)
            end

            # For providers with no runtime --model flag (e.g. kiro-cli, model_flag: ""),
            # persist the model to the provider's settings store before spawning. Discord
            # dispatches its own agents and never calls core's run_agent, so we invoke the
            # same helper here — running it under the fully-assembled spawn_env so the write
            # targets the correct account's KIRO_HOME. No-op when a model_flag is configured.
            # explicit_model tells the helper whether this came from an inline tag: an explicit
            # [auto] writes (a deliberate reset), a defaulted "auto" does not. Guard the kwarg
            # against older core builds whose apply_settings_model has no `explicit:` param.
            if defined?(apply_settings_model)
              if method(:apply_settings_model).parameters.any? { |t, n| t == :key && n == :explicit }
                apply_settings_model(model, resolved, spawn_env, explicit: explicit_model)
              else
                apply_settings_model(model, resolved, spawn_env)
              end
            end

            head_before, status_before = capture_brainiac_state(project_config, work_dir)
            prompt_mode = resolved["prompt_mode"] || "stdin"

            started_at = Time.now
            pid = spawn(spawn_env, *cmd,
                        chdir: work_dir,
                        **(prompt_mode == "stdin" ? { in: prompt_file } : {}),
                        out: [log_file, "w"],
                        err: %i[child out])

            register_session(session_key, pid, log_file: log_file,
                                               message_id: message_id, channel_id: channel_id,
                                               supersede_key: supersede_key,
                                               draft_files: [response_file, meta_file],
                                               agent_name: agent_name, title: title)

            monitor_agent(
              pid: pid, session_key: session_key, agent_name: agent_name,
              agent_config_name: agent_config_name, channel_id: channel_id,
              message_id: message_id, bot_token: bot_token, response_file: response_file,
              meta_file: meta_file, prompt_file: prompt_file, log_file: log_file,
              attachment_paths: attachment_paths, project_config: project_config,
              head_before: head_before, status_before: status_before,
              supersede_key: supersede_key,
              resolved: resolved, model: model, work_dir: work_dir, started_at: started_at,
              profile: effective_profile
            )
          end

          # Build a { "GH_TOKEN" => ... } env hash so the spawned agent's `gh`
          # and `git` invocations authenticate as the agent's own GitHub App bot
          # rather than the host's personal `gh auth`. This is what makes the
          # prompt's `gh pr create` open PRs under e.g. galen[bot].
          #
          # Reuses the brainiac-github plugin's AppClient. The github plugin is
          # optional, so everything is guarded: if it isn't loaded, or no app is
          # configured for the agent (or the shared "brainiac" app), we return an
          # empty hash and `gh` falls back to whatever's authenticated on the box.
          def github_agent_token_env(agent_name, project_config)
            return {} unless agent_name && project_config

            repo = project_config["github_repo"]
            return {} unless repo && !repo.to_s.empty?

            return {} unless defined?(Brainiac::Plugins::Github::AppClient)

            client = Brainiac::Plugins::Github::AppClient
            effective_agent = if client.configured?(agent_name)
                                agent_name
                              elsif client.configured?("brainiac")
                                "brainiac"
                              end
            return {} unless effective_agent

            repo_owner = repo.to_s.split("/").first
            token = client.installation_token_for(effective_agent, repo_owner: repo_owner)
            return {} unless token && !token.empty?

            { "GH_TOKEN" => token }
          rescue StandardError => e
            LOG.warn "[Discord:#{agent_name}] Could not mint GitHub App token: #{e.message}" if defined?(LOG)
            {}
          end

          def capture_brainiac_state(project_config, work_dir)
            return [nil, nil] unless project_config

            pk = PROJECTS.find { |_k, v| v == project_config }&.first
            pk == "brainiac" ? capture_git_state(work_dir) : [nil, nil]
          end

          # Fetch ALL messages in a thread (paginated), returning formatted lines.
          def fetch_full_thread_history(channel_id, before_message_id, token:)
            all_messages = []
            cursor = before_message_id
            limit = 100

            loop do
              url = "/channels/#{channel_id}/messages?before=#{cursor}&limit=#{limit}"
              batch = Api.request(:get, url, token: token)
              break unless batch.is_a?(Array) && batch.any?

              all_messages.concat(batch)
              break if batch.size < limit

              cursor = batch.last["id"]
            end

            return "" if all_messages.empty?

            lines = all_messages.reverse.filter_map do |msg|
              author = msg.dig("author", "username") || "unknown"
              content = msg["content"]&.strip || ""
              next if content.empty?

              "#{author}: #{content}"
            end

            lines.join("\n")
          rescue StandardError => e
            LOG.warn "[Discord] Failed to fetch full thread history: #{e.message}" if defined?(LOG)
            ""
          end

          # Spawn a synchronous agent session to review full thread history and update memory.
          # This runs BEFORE the main [fresh] dispatch so the new session gets up-to-date memory.
          def refresh_memory_from_thread(agent_key:, agent_name:, bot_token:, channel_id:, message_id:,
                                         card_id:, project_config:, cli_provider_override:, work_dir:,
                                         timestamp:, response_dir:)
            Api.add_reaction(channel_id, message_id, "📖", token: bot_token)
            LOG.info "[Discord:#{agent_name}] [fresh] Refreshing memory from full thread history" if defined?(LOG)

            full_history = fetch_full_thread_history(channel_id, message_id, token: bot_token)
            if full_history.empty?
              LOG.info "[Discord:#{agent_name}] [fresh] No thread history to review — skipping memory refresh" if defined?(LOG)
              Api.remove_reaction(channel_id, message_id, "📖", token: bot_token)
              Api.add_reaction(channel_id, message_id, "🔄", token: bot_token)
              return
            end

            agent_config_name = agent_key.downcase.gsub(/[^a-z0-9-]/, "-")
            memory_dir = memory_dir_for(agent_name)
            memory_file = File.join(memory_dir, "card-#{card_id}.md")

            prompt = build_memory_refresh_prompt(
              agent_name: agent_name, memory_file: memory_file, full_history: full_history, card_id: card_id
            )

            prompt_file = File.join(response_dir, "discord-memory-refresh-#{timestamp}-#{agent_key}-#{message_id}.md")
            File.write(prompt_file, prompt)

            resolved = resolve_project_cli_config(project_config || DEFAULT_PROJECT,
                                                  cli_provider_override: cli_provider_override, agent_name: agent_name)
            # Use a fast model for memory refresh (sonnet or haiku) — we just need it to read and summarize
            refresh_model = (resolved["allowed_models"] || {})["sonnet"] || "claude-sonnet-4.6"
            cmd = build_agent_cmd(resolved, agent_config_name: agent_config_name, model: refresh_model,
                                            effort: "low", prompt_file: prompt_file, resume: false)

            log_file = File.join(response_dir, "discord-memory-refresh-#{timestamp}-#{agent_key}-#{message_id}.log")
            spawn_env = agent_env_for(agent_name)
            prompt_mode = resolved["prompt_mode"] || "stdin"

            LOG.info "[Discord:#{agent_name}] [fresh] Spawning memory refresh (model: #{refresh_model}), log: #{log_file}" if defined?(LOG)

            pid = spawn(spawn_env, *cmd,
                        chdir: work_dir,
                        **(prompt_mode == "stdin" ? { in: prompt_file } : {}),
                        out: [log_file, "w"],
                        err: %i[child out])

            # Wait synchronously — the main dispatch doesn't start until memory is updated
            Process.wait(pid)
            exit_status = $CHILD_STATUS.exitstatus

            if exit_status.zero?
              LOG.info "[Discord:#{agent_name}] [fresh] Memory refresh completed successfully" if defined?(LOG)
            elsif defined?(LOG)
              LOG.warn "[Discord:#{agent_name}] [fresh] Memory refresh failed (exit: #{exit_status}), proceeding anyway"
            end

            Api.remove_reaction(channel_id, message_id, "📖", token: bot_token)
            Api.add_reaction(channel_id, message_id, "🔄", token: bot_token)
          rescue StandardError => e
            LOG.error "[Discord:#{agent_name}] [fresh] Memory refresh error: #{e.message}" if defined?(LOG)
            Api.remove_reaction(channel_id, message_id, "📖", token: bot_token)
            Api.add_reaction(channel_id, message_id, "🔄", token: bot_token)
          end

          # Build the prompt for the memory-refresh agent. This agent reads the full thread
          # and updates the memory file so the fresh session starts with accurate context.
          def build_memory_refresh_prompt(agent_name:, memory_file:, full_history:, card_id:)
            <<~PROMPT
              You are #{agent_name}. Your only job in this session is to update your memory file.

              ## Instructions
              1. Read your current memory file at `#{memory_file}` (it may be empty or outdated)
              2. Review the complete thread conversation below
              3. Rewrite the memory file with an accurate, comprehensive summary that captures:
                 - The original topic/question that started the thread
                 - All major topics discussed, decisions made, and direction changes
                 - Current status of any implementation work
                 - Key file paths, branch names, PR URLs mentioned
                 - Open questions or next steps
                 - Any user preferences or corrections expressed
              4. Write the updated content to `#{memory_file}`

              ## Rules
              - Don't produce any other output or write any other files
              - Don't make code changes
              - Don't create branches or commits
              - Focus purely on creating an accurate memory summary
              - Keep it concise but complete — future sessions depend on this
              - Preserve any information from the existing memory that's still relevant

              ## Complete Thread History (oldest first)
              ```
              #{full_history}
              ```
            PROMPT
          end

          def monitor_agent(pid:, session_key:, agent_name:, agent_config_name:, channel_id:, message_id:,
                            bot_token:, response_file:, meta_file:, prompt_file:, log_file:,
                            attachment_paths:, project_config:, head_before:, status_before:, supersede_key: nil,
                            resolved: nil, model: nil, work_dir: nil, started_at: nil, profile: nil)
            Thread.new do
              Process.wait(pid)
              exit_status = $CHILD_STATUS

              # Clean up any pending messages that the agent may not have consumed
              clear_pending_messages(supersede_key) if supersede_key

              session_cancelled = ACTIVE_SESSIONS_MUTEX.synchronize { !ACTIVE_SESSIONS.key?(session_key) }

              # Record a durable session-history entry regardless of how the session ended.
              # Discord dispatches its own agents (bypassing core's run_agent/handle_agent_completion),
              # so without this hook Discord sessions never land in ~/.brainiac/session-history.jsonl.
              archive_discord_session_history(
                agent_name: agent_name, agent_config_name: agent_config_name,
                channel_id: channel_id, message_id: message_id, log_file: log_file,
                resolved: resolved, model: model, work_dir: work_dir, started_at: started_at,
                exit_status: exit_status, profile: profile
              )

              # Capture and store the CLI session id for future --resume-id dispatches.
              # This allows resuming the specific session for this worktree rather than
              # whichever session was globally last. The session id gets stored on the
              # work item (keyed by agent_cli and worktree), and cli_session_id_for will
              # retrieve it when resolve_resume is called.
              capture_discord_session_id(resolved: resolved, work_dir: work_dir, agent_name: agent_name)

              if exit_status.signaled? || session_cancelled
                handle_cancelled(exit_status, session_cancelled, agent_name, message_id,
                                 response_file, meta_file, prompt_file, attachment_paths)
                next
              end

              handle_completed(
                exit_status: exit_status, agent_name: agent_name, agent_config_name: agent_config_name,
                channel_id: channel_id, message_id: message_id, bot_token: bot_token,
                response_file: response_file, meta_file: meta_file, log_file: log_file,
                project_config: project_config, head_before: head_before, status_before: status_before
              )

              schedule_temp_cleanup(prompt_file, attachment_paths)
            rescue StandardError => e
              LOG.error "[Discord:#{agent_name}] Error monitoring agent: #{e.message}" if defined?(LOG)
              Api.add_reaction(channel_id, message_id, "❌", token: bot_token)
            end
          end

          def handle_cancelled(exit_status, session_cancelled, agent_name, message_id,
                               response_file, meta_file, prompt_file, attachment_paths)
            reason = session_cancelled ? "cancelled" : "superseded (signal: #{exit_status.termsig})"
            LOG.info "[Discord:#{agent_name}] Agent was #{reason} for message #{message_id}" if defined?(LOG)
            [response_file, meta_file].each { |f| FileUtils.rm_f(f) }
            schedule_temp_cleanup(prompt_file, attachment_paths)
          end

          # Record a durable session-history entry for a finished Discord session.
          #
          # Discord runs agents via its own spawn_agent/monitor_agent path and never
          # touches core's handle_agent_completion, which is the single choke point that
          # normally calls archive_session_history. As a result, Discord sessions were
          # missing entirely from ~/.brainiac/session-history.jsonl (only fizzy/github/etc
          # showed up). This bridges that gap by building the ctx archive_session_history
          # expects and calling it directly, with source: :discord.
          #
          # Fully best-effort: archive_session_history already rescues internally, but we
          # guard here too so a history failure can never break Discord's completion path.
          def archive_discord_session_history(agent_name:, agent_config_name:, channel_id:, message_id:,
                                              log_file:, resolved:, model:, work_dir:, started_at:, exit_status:,
                                              profile: nil)
            return unless defined?(archive_session_history)

            ctx = {
              agent_name: agent_name,
              agent_config_name: agent_config_name,
              source: :discord,
              channel_id: channel_id,
              source_context: { channel_id: channel_id, message_id: message_id },
              log_file: log_file,
              resolved: resolved,
              chdir: work_dir,
              agent_cli: resolved && resolved["agent_cli"],
              model: model,
              profile: profile,
              started_at: started_at
            }

            archive_session_history(
              ctx: ctx,
              exit_status: exit_status.exitstatus,
              signaled: exit_status.signaled?
            )
          rescue StandardError => e
            LOG.warn "[Discord:#{agent_name}] Failed to archive session history: #{e.message}" if defined?(LOG)
          end

          # Capture and store the CLI session id after a Discord dispatch completes.
          #
          # Discord threads get worktrees registered as work items (via register_work_item
          # in create_thread_worktree), so we can use the core's capture_cli_session_id
          # to store the session id on the work item. On future dispatches, resolve_resume
          # calls cli_session_id_for which retrieves this stored id, enabling accurate
          # --resume-id targeting instead of resuming whichever session was globally last.
          #
          # Fully best-effort: capture_cli_session_id already logs failures internally,
          # but we guard here too so a session capture failure never breaks Discord's flow.
          def capture_discord_session_id(resolved:, work_dir:, agent_name:)
            return unless defined?(capture_cli_session_id)
            return unless resolved && work_dir

            capture_cli_session_id(resolved: resolved, chdir: work_dir)
          rescue StandardError => e
            LOG.warn "[Discord:#{agent_name}] Failed to capture session id: #{e.message}" if defined?(LOG)
          end

          def handle_completed(exit_status:, agent_name:, agent_config_name:, channel_id:, message_id:,
                               bot_token:, response_file:, meta_file:, log_file:,
                               project_config:, head_before:, status_before:)
            LOG.info "[Discord:#{agent_name}] Agent finished for message #{message_id} (exit: #{exit_status.exitstatus})" if defined?(LOG)

            if exit_status.exitstatus && exit_status.exitstatus != 0 && !File.exist?(response_file)
              if transient_cli_error?(log_file)
                LOG.warn "[Discord:#{agent_name}] Transient CLI error for message #{message_id} — reacting instead of crash notify" if defined?(LOG)
                Api.remove_reaction(channel_id, message_id, "👀", token: bot_token)
                Api.add_reaction(channel_id, message_id, "⚡", token: bot_token)
                return
              end

              notify_agent_crash(
                exit_status: exit_status.exitstatus, log_file: log_file,
                agent_name: agent_name, source: :discord,
                source_context: { channel_id: channel_id, message_id: message_id, bot_token: bot_token },
                project_config: project_config
              )
            elsif exit_status.exitstatus && exit_status.exitstatus != 0
              if defined?(LOG)
                LOG.warn "[Discord:#{agent_name}] Agent exited with code #{exit_status.exitstatus} but response file exists — " \
                         "likely crashed during post-task reflection."
              end
              log_post_task_crash_diagnostics(log_file, agent_name)
            end

            extract_response_from_log(response_file, meta_file, log_file, exit_status, agent_name, agent_config_name, message_id)
            deliver_response(agent_name, channel_id, message_id, bot_token, response_file, meta_file)
            update_brain_after_session(agent_name, message_id)

            project_key = PROJECTS.find { |_k, v| v == project_config }&.first
            check_brainiac_restart(head_before, status_before, project_config&.dig("repo_path"), project_key, agent_config_name)
          end

          def deliver_response(agent_name, channel_id, message_id, bot_token, response_file, meta_file)
            Api.remove_reaction(channel_id, message_id, "👀", token: bot_token)
            sleep 0.5

            delivered = Delivery.deliver_draft(response_file, meta_file)
            return if delivered

            response_basename_check = File.basename(response_file)
            already_posted = File.exist?(File.join(Delivery::POSTED_DIR, response_basename_check))
            return if already_posted

            LOG.warn "[Discord:#{agent_name}] No response produced for message #{message_id}" if defined?(LOG)
            Api.add_reaction(channel_id, message_id, "😶", token: bot_token)
          end

          def update_brain_after_session(agent_name, message_id)
            qmd_out, qmd_status = Open3.capture2e("qmd", "update")
            if qmd_status.success?
              LOG.info "[Brain] qmd update completed after #{agent_name} Discord session" if defined?(LOG)
            elsif defined?(LOG)
              LOG.warn "[Brain] qmd update failed: #{qmd_out.strip}"
            end

            brain_push(message: "#{agent_name}: discord-#{message_id}")
          end

          def schedule_temp_cleanup(prompt_file, attachment_paths)
            Thread.new do
              sleep 300
              [prompt_file, *attachment_paths].each { |f| FileUtils.rm_f(f) }
            end
          end

          def extract_response_from_log(response_file, meta_file, log_file, exit_status, agent_name, agent_config_name, message_id)
            return if File.exist?(response_file) || !File.exist?(log_file)

            log_content = File.read(log_file)

            if exit_status.exitstatus != 0 && log_content.match?(/InternalServerError|Encountered an unexpected error|Failed to receive the next message/i)
              LOG.warn "[Discord:#{agent_name}] Agent hit an upstream error for message #{message_id}" if defined?(LOG)
              File.write(response_file, "_Sorry, I hit a temporary error on the backend. Please try again._")
            elsif log_content.match?(/Opening browser\.\.\.|Press \(\^\) \+ C to cancel/)
              if defined?(LOG)
                LOG.error "[Discord:#{agent_name}] Auth failure detected — re-authenticate with: kiro-cli --agent #{agent_config_name} chat"
              end
              FileUtils.rm_f(meta_file)
            else
              clean_output = clean_agent_log(log_content)

              if !clean_output.empty? && clean_output.length > 20
                File.write(response_file, clean_output)
                LOG.info "[Discord:#{agent_name}] Extracted response from log (#{clean_output.length} chars)" if defined?(LOG)
              elsif exit_status.exitstatus&.zero?
                # Clean exit with nothing to post: say so in the thread instead of leaving silence.
                # Non-zero exits are already reported by notify_agent_crash or the ⚡ reaction.
                LOG.warn "[Discord:#{agent_name}] Agent exited cleanly without a response for message #{message_id}" if defined?(LOG)
                File.write(response_file, "_#{agent_name} finished without writing a response. Log: `#{log_file}`_")
              end
            end
          end

          # Reduce raw CLI output to the agent's final answer.
          #
          # The multi-line patterns rely on Ruby's /m (dot matches newline): each one deletes
          # everything up to the end of the last marker line, keeping only what follows the
          # final tool call. Trailers that come *after* the answer (kiro's "▸ Time: …" and
          # "▸ Credits: …" lines) must be removed line by line first, or they wipe the answer too.
          def clean_agent_log(log_content)
            log_content
              .gsub(/\e\[[0-9;]*[a-zA-Z]|\e\[\?[0-9;]*[a-zA-Z]/, "")
              .gsub(/\e\][^\a]*\a/, "")
              .delete("\r")
              .gsub(/^[ \t]*▸ (?:Time|Credits):.*$/, "")
              .gsub(/^.*?(using tool:.*?)$/m, "")
              .gsub(/\A.*^\[(?:tool|sandbox)\] [^\n]*$/m, "")
              .gsub(/^.*?✓.*?$/m, "")
              .gsub(/^.*?Loading\.\.\..*?$/m, "")
              .gsub(/^.*?Completed in.*?$/m, "")
              .strip
          end

          # Detect transient CLI errors that don't warrant a full crash notification.
          # These are random upstream failures (model timeouts, tool approval glitches)
          # that resolve on retry — reacting with an emoji is sufficient.
          TRANSIENT_CLI_ERROR_PATTERN = # rubocop:disable Lint/UselessConstantScoping
            /
              Failed\sto\sreceive\sthe\snext\smessage|
              Kiro\sfailed\sto\sgenerate\sa\sresponse|
              Tool\sapproval\srequired\sbut\s--no-interactive|
              Kiro\sis\shaving\strouble\sresponding
            /ix # rubocop:enable Lint/UselessConstantScoping

          def transient_cli_error?(log_file)
            return false unless log_file && File.exist?(log_file)

            # Read last 4KB to avoid loading huge logs — transient errors appear at the end
            File.open(log_file, "rb") do |f|
              size = f.size
              f.seek([size - 4096, 0].max)
              tail = f.read
              tail.match?(TRANSIENT_CLI_ERROR_PATTERN)
            end
          rescue StandardError
            false
          end

          def log_post_task_crash_diagnostics(log_file, agent_name)
            return unless log_file && File.exist?(log_file)

            content = File.read(log_file)
            lines = content.lines.map { |l| l.gsub(/\e\[[0-9;]*[a-zA-Z]/, "").rstrip }

            last_tool_idx = lines.rindex { |l| l.include?("using tool:") }
            last_tool = last_tool_idx ? lines[last_tool_idx].strip : "unknown"
            error_lines = lines.grep(/^error:|Tool approval required|Failed to receive/i)
            tool_count = lines.count { |l| l.include?("using tool:") }
            log_size_kb = (File.size(log_file) / 1024.0).round(1)

            LOG.warn "[Discord:#{agent_name}] Post-task crash diagnostics:" if defined?(LOG)
            LOG.warn "[Discord:#{agent_name}]   Log size: #{log_size_kb}KB, tool calls: #{tool_count}" if defined?(LOG)
            LOG.warn "[Discord:#{agent_name}]   Last successful tool: #{last_tool[0..120]}" if defined?(LOG)
            error_lines.each { |l| LOG.warn "[Discord:#{agent_name}]   Error: #{l.strip[0..200]}" } if defined?(LOG)
          rescue StandardError => e
            LOG.warn "[Discord:#{agent_name}] Could not read crash diagnostics: #{e.message}" if defined?(LOG)
          end
        end
      end
    end
  end
end
