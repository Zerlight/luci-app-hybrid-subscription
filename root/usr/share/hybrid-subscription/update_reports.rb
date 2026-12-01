# frozen_string_literal: true

module HybridSubscription
  module UpdateReports
    # Keep one compact receipt per source. A coalesced publication can complete
    # several receipts; an older worker must never overwrite a later refresh.
    def update_reports
      update_pending('update-reports.json') { |reports| yield reports }
      true
    rescue Errno::ENOSPC, Errno::EROFS, IOError
      # Diagnostics may be unavailable even after the cache or release committed.
      false
    end

    def record_update(id, attempts, **fields)
      report = {'at'=>now, 'origin'=>attempts.nil? ? 'file' : 'download', 'attempts'=>attempts || []}.merge(fields.transform_keys(&:to_s))
      update_reports { |reports| reports[id] = report }
    end

    def publication_receipts
      read(path('publication-receipts.json'))
    end

    # Keep committed receipts by ticket so a later refresh of the same profile can proceed.
    def recover_publication_reports
      receipts = publication_receipts
      return if receipts.empty?
      file = path('publication-receipts.json')
      active = published
      before = JSON.generate(receipts)
      receipts.delete_if do |_, receipt|
        receipt['committed'] = true if active[receipt['profile']] == receipt['release']
        !receipt['committed']
      end
      # Persist proof while the pointer still names the release, before it can advance again.
      if JSON.generate(receipts) != before
        atomic(file, receipts)
        File.open(@dir, &:fsync)
      end
      update_pending do |items|
        items.delete_if { |_, item| receipts.key?(item['ticket']) }
      end
      delivered = receipts.reject! do |ticket, receipt|
        state = receipt.fetch('state')
        details = state == 'published' ? receipt.slice('release', 'apply', 'apply_job') : {}
        report_publication(receipt['profile'], ticket, state, details)
      end
      if delivered
        File.open(@dir, &:fsync)
        atomic(file, receipts)
      end
    end

    def report_publication(profile, ticket, state, details = {}, sources: nil)
      return unless ticket
      update_reports do |reports|
        reports.each do |source, report|
          next if sources && !sources.include?(source)
          row = report.dig('profiles', profile)
          next unless row && row['ticket'] == ticket
          next if row['state'] == 'published' && state != 'published'
          if row['state'] == 'published'
            # Replaying a pointer commit must preserve an already completed apply.
            row.merge!(details.slice('retention_error'))
            next
          end
          row.delete('ticket') if state == 'skipped'
          row.delete('error')
          row.merge!(details).merge!('state'=>state)
        end
      end
    end

    def report_job(job)
      result = job['result'] || {}
      if job['kind'] == 'auto_publish'
        return if result['retry_job']
        state = if job['review']
          'review'
        elsif job['state'] == 'failed'
          job['retry_at'] ? 'retry' : 'failed'
        elsif result['unchanged']
          'unchanged'
        elsif result['skipped']
          'skipped'
        end
        report_publication(job['value'], job['ticket'], state, job.slice('error')) if state
      elsif job['kind'] == 'apply' && (outcome = apply_outcome(job))
        report_apply(job['value'], job['id'], outcome)
      end
    end

    def apply_outcome(job)
      case job['state']
      when 'failed'
        {'apply'=>'failed', 'error'=>job['error']}
      when 'completed'
        result = job['result'] || {}
        state = if result['openclash_stopped']
          'stopped'
        elsif result['skipped']
          'skipped'
        else
          'applied'
        end
        {'apply'=>state}
      end
    end

    def report_apply(profile, id, outcome)
      update_reports do |reports|
        reports.each_value do |report|
          row = report.dig('profiles', profile)
          next unless row && row['apply_job'] == id
          row.delete('error')
          row.merge!(outcome)
        end
      end
    end
  end
end
