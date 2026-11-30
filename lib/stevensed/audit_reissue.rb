# frozen_string_literal: true

module Stevensed
  # StevensED: audit logs of records imported from the former DocuSeal cloud account, reissued in the StevensED format
  # (decision of 29 November 2026, recorded in the release notes).
  #
  # - The original DocuSeal audit log stays attached, unaltered, as original_audit_trail.
  # - The signer details that the import did not carry (IP address, session ID, user agent, time zone, email
  #   verification) are transcribed verbatim from the original, each with its page and line, into a JSON record
  #   attached as audit_reissue_record. Every value is checked against the text of the original PDF, and the stored
  #   signed documents and signer emails against the original, before anything is written. Nothing is inferred or
  #   normalised: a line that wraps is kept as the lines printed, and a detail the original lacks reads "not recorded".
  # - The reissued log (Submissions::GenerateAuditTrail with this record present) says that DocuSeal recorded the
  #   events and sealed the documents, gives the original's SHA-256, embeds the original file byte for byte and
  #   reproduces its pages in an annex. Native records keep the standard log.
  module AuditReissue
    SCHEMA = 1
    # Named in code, not in the translations, which Stevensed::I18nWhiteLabel rewrites.
    ISSUER = 'DocuSeal'
    NOT_RECORDED = 'not recorded'
    TRANSCRIBER = 'Stevensed::AuditReissue 1 (PDFium text extraction)'
    EMBEDDED_FILENAME = 'original-audit-log-docuseal.pdf'
    EMAIL = /\A[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\z/
    DETAILS = {
      'Email verification:' => 'email_verification',
      'Phone verification:' => 'phone_verification',
      'IP:' => 'ip',
      'Session ID:' => 'session_id',
      'User agent:' => 'user_agent',
      'Time zone:' => 'time_zone'
    }.freeze
    SIGNER_FIELDS = %w[role email_verification ip session_id user_agent time_zone].freeze
    TRANSCRIBED_SIGNER_FIELDS = (['email'] + SIGNER_FIELDS).freeze
    DOCUMENT_FIELDS = %w[original_sha256 result_sha256 generated_at].freeze
    NOT_A_ROLE = /\A(Generated at:|Result SHA256:|Original SHA256:|Envelope ID:|[A-Za-z0-9_-]{43}=\z)/
    ORIGINAL_LABEL = 'Original SHA256:'
    RESULT_LABEL = 'Result SHA256:'
    GENERATED_LABEL = 'Generated at:'

    MismatchError = Class.new(StandardError)

    module_function

    def record(submission)
      attachment = submission.audit_reissue_record_attachment

      JSON.parse(attachment.blob.download) if attachment
    end

    # The lines of each page as PDFium extracts them, numbered from 1: [[page, line, text], ...].
    def lines(bytes)
      Pdfium::Document.open_bytes(bytes) do |doc|
        doc.page_count.times.flat_map do |index|
          page = doc.get_page(index)

          page.text.split(/\r?\n/).each_with_index.map { |text, line| [index + 1, line + 1, text] }
        ensure
          page&.close
        end
      end
    end

    # A transcribed value: the lines printed in the original and where each one is.
    def field(rows)
      { 'text' => rows.map(&:last), 'source' => rows.map { |page, line, _| { 'page' => page, 'line' => line } } }
    end

    def not_recorded
      { 'text' => [NOT_RECORDED], 'source' => [] }
    end

    def strip_label(text, label)
      text.delete_prefix(label).strip
    end

    # Builds the record for a submission from its original audit log. Raises MismatchError when the original and the
    # stored record disagree.
    def transcribe(submission, original_attachment)
      bytes = original_attachment.blob.download
      rows = lines(bytes)
      event_log = rows.index { |_, _, text| text.strip == 'Event Log' }

      raise MismatchError, "envelope #{submission.id}: the original has no Event Log heading" unless event_log

      head = rows.first(event_log)

      record = {
        'schema' => SCHEMA,
        'submission_id' => submission.id,
        'source' => 'DocuSeal (cloud) audit log',
        'transcriber' => TRANSCRIBER,
        'transcribed_at' => Time.current.utc.iso8601,
        'imported_at' => original_attachment.created_at.utc.iso8601,
        'original' => {
          'sha256' => Digest::SHA256.hexdigest(bytes),
          'blob_id' => original_attachment.blob_id,
          'filename' => original_attachment.blob.filename.to_s,
          'byte_size' => bytes.bytesize,
          'pages' => rows.map(&:first).max,
          'envelope_line' => field(head.select { |_, _, text| text.start_with?('Envelope ID:') }.first(1))
        },
        'documents' => transcribe_documents(head),
        'signers' => transcribe_signers(head)
      }

      verify!(submission, record, bytes)

      record
    end

    def transcribe_documents(head)
      documents = []

      head.each_with_index do |(_, _, text), index|
        stripped = text.strip

        if stripped.end_with?(ORIGINAL_LABEL)
          documents << { 'original_sha256' => field(head[index + 1, 1]) }
        elsif stripped == RESULT_LABEL && documents.last
          documents.last['result_sha256'] = field(head[index + 1, 1])
        elsif stripped.start_with?(GENERATED_LABEL) && documents.last && !documents.last.key?('generated_at')
          documents.last['generated_at'] = field([head[index]])
        end
      end

      documents
    end

    def transcribe_signers(head)
      signers = []

      head.each_with_index do |(page, line, text), index|
        following = head[index + 1]&.last.to_s

        next unless text.strip.match?(EMAIL) && following.start_with?(*DETAILS.keys)

        previous = head[index - 1] if index.positive?
        role = previous && previous[0] == page && !previous.last.strip.match?(NOT_A_ROLE) ? field([previous]) : nil
        signer = { 'email' => field([[page, line, text.strip]]), 'role' => role || not_recorded }

        details_from(head, index + 1).each { |key, value| signer[key] = value }
        SIGNER_FIELDS.each { |key| signer[key] ||= not_recorded }

        signers << signer
      end

      signers
    end

    # The detail lines after a signer's email. A user agent may wrap onto following lines; those lines are kept as
    # printed, up to the next detail label.
    def details_from(head, start)
      details = {}
      key = nil
      index = start

      while (row = head[index])
        label = DETAILS.keys.find { |prefix| row.last.start_with?(prefix) }

        if label
          key = DETAILS[label]
          details[key] = { 'rows' => [[row[0], row[1], strip_label(row.last, label)]] }
        elsif key == 'user_agent' && head[(index + 1)..(index + 3)].to_a.any? { |r| r.last.start_with?(*DETAILS.keys) }
          details[key]['rows'] << row
        else
          break
        end

        index += 1
      end

      details.transform_values { |value| field(value['rows']) }
    end

    # Checks the record against the original's own text and against the stored record. Every transcribed line must be
    # found at its page and line, every stored signed document must match a Result SHA256 in the original, and every
    # signer must match one signer of the original by email.
    def verify!(submission, record, bytes)
      fail_with = ->(message) { raise MismatchError, "envelope #{submission.id}: #{message}" }

      verify_lines!(record, bytes, fail_with)
      verify_documents!(submission, record, fail_with)
      verify_signers!(submission, record, fail_with)

      true
    end

    def verify_lines!(record, bytes, fail_with)
      text_at = lines(bytes).to_h { |page, line, text| [[page, line], text] }

      each_field(record) do |name, value|
        value['source'].zip(value['text']).each do |source, text|
          next if text_at[[source['page'], source['line']]]&.include?(text)

          fail_with.call("#{name} not found at page #{source['page']}, line #{source['line']}")
        end
      end
    end

    def result_hex(document)
      document.dig('result_sha256', 'text', 0)&.then { |value| Base64.urlsafe_decode64(value).unpack1('H*') }
    end

    def verify_documents!(submission, record, fail_with)
      last_submitter = submission.submitters.select(&:completed_at?).max_by(&:completed_at)
      stored = last_submitter.documents.map { |attachment| Digest::SHA256.hexdigest(attachment.blob.download) }
      unmatched = stored - record['documents'].filter_map { |document| result_hex(document) }

      fail_with.call("#{unmatched.size} stored signed document(s) not in the original") if unmatched.any?

      record['documents'].each do |document|
        hex = result_hex(document)
        document['stored_sha256'] = hex if stored.include?(hex)
      end
    end

    def verify_signers!(submission, record, fail_with)
      emails = record['signers'].map { |signer| signer.dig('email', 'text', 0).downcase }
      by_email = submission.submitters.index_by { |submitter| submitter.email.to_s.downcase }

      # DocuSeal prints the time zone after the user agent. Without it the end of a wrapped user agent is not certain.
      record['signers'].each_with_index do |signer, index|
        next if display(signer['user_agent']).nil? || display(signer['time_zone'])

        fail_with.call("signer #{index + 1}: user agent without a following time zone line")
      end

      fail_with.call('signer emails differ from the original') unless emails.sort == by_email.keys.sort
      fail_with.call('two signers share an email') if emails.uniq.size != emails.size

      record['signers'].each_with_index { |signer, index| signer['submitter_id'] = by_email[emails[index]].id }
    end

    def each_field(record, &)
      record['original']['envelope_line'].then { |value| yield('envelope line', value) }

      record['documents'].each_with_index do |document, index|
        DOCUMENT_FIELDS.each do |key|
          yield("document #{index + 1} #{key}", document[key]) if document[key]
        end
      end

      record['signers'].each_with_index do |signer, index|
        TRANSCRIBED_SIGNER_FIELDS.each { |key| yield("signer #{index + 1} #{key}", signer[key]) }
      end
    end

    # Transcribed lines as printed, or "Not recorded" with the original named.
    def display(value)
      text = Array.wrap(value&.dig('text'))

      text == [NOT_RECORDED] || text.empty? ? nil : text.join("\n")
    end

    def signer_for(record, submitter)
      record&.dig('signers')&.find { |signer| signer['submitter_id'] == submitter.id }
    end

    def source_range(signer)
      sources = SIGNER_FIELDS.flat_map { |key| signer.dig(key, 'source').to_a } + signer.dig('email', 'source').to_a

      return if sources.empty?

      pages = sources.pluck('page').uniq
      lines = sources.pluck('line')

      { page: pages.first, from: lines.min, to: lines.max, pages: }
    end

    # Embeds the original file in the reissued PDF and appends its pages after the annex heading page.
    def append_annex(document, original_bytes, filename: EMBEDDED_FILENAME)
      document.files.add(StringIO.new(original_bytes), name: filename, mime_type: 'application/pdf',
                                                       description: 'Original audit trail as issued by DocuSeal',
                                                       embed: true)

      original = HexaPDF::Document.new(io: StringIO.new(original_bytes))
      original.pages.each { |page| document.pages << document.import(page) }

      document
    end

    # Moves the original to original_audit_trail, attaches the record, generates the reissue and checks the result.
    # With dry_run: true, only transcribes and verifies, and returns the record.
    def reissue!(submission, expected_sha256:, import_dir: nil, dry_run: true)
      submission = Submission.preload(submitters: { documents_attachments: :blob }).find(submission.id)
      original = submission.audit_trail_attachment

      raise MismatchError, "envelope #{submission.id}: already reissued" if submission.original_audit_trail.attached?
      raise MismatchError, "envelope #{submission.id}: no audit log" unless original

      checksum = original.blob.checksum
      record = transcribe(submission, original)

      raise MismatchError, "envelope #{submission.id}: original hash differs from the snapshot" if
        record.dig('original', 'sha256') != expected_sha256

      import_files = import_dir ? Dir.glob(File.join(import_dir, '*', 'audit-log.pdf')) : []

      if import_dir && import_files.none? { |file| Digest::SHA256.file(file).hexdigest == expected_sha256 }
        raise MismatchError, "envelope #{submission.id}: no import file with the snapshot hash"
      end

      return record if dry_run

      submission.transaction do
        original.update_columns(name: 'original_audit_trail')

        ActiveStorage::Attachment.create!(
          name: 'audit_reissue_record', record: submission,
          blob: ActiveStorage::Blob.create_and_upload!(io: StringIO.new(JSON.pretty_generate(record)),
                                                       filename: "audit-reissue-record-#{submission.id}.json",
                                                       content_type: 'application/json')
        )
      end

      submission = Submission.find(submission.id)
      Submissions::GenerateAuditTrail.call(submission)

      check!(submission.reload, expected_sha256:, checksum:)

      record
    end

    def check!(submission, expected_sha256:, checksum:)
      original = submission.original_audit_trail_attachment
      reissued = submission.audit_trail_attachment

      raise MismatchError, 'original missing after reissue' unless original
      raise MismatchError, 'original checksum changed' unless original.blob.checksum == checksum
      original_sha256 = Digest::SHA256.hexdigest(original.blob.download)

      raise MismatchError, 'original hash changed' if original_sha256 != expected_sha256
      raise MismatchError, 'reissued log missing' unless reissued && reissued.blob_id != original.blob_id


      pdf = HexaPDF::Document.new(io: StringIO.new(reissued.blob.download))
      embedded = pdf.files.find { |spec| spec.path == EMBEDDED_FILENAME }

      raise MismatchError, 'original not embedded in the reissue' unless embedded

      embedded_sha256 = Digest::SHA256.hexdigest(embedded.embedded_file_stream.stream)

      raise MismatchError, 'embedded original differs' if embedded_sha256 != expected_sha256

      true
    end
  end
end
