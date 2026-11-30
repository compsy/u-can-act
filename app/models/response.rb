# frozen_string_literal: true

class Response < ApplicationRecord
  # Keep the RECENT_PAST check at 2 hours. Resolve the voormeting problem by updating
  # the open_duration of the voormeting measurement of the student and mentor protocol
  # to be nil.
  RECENT_PAST = 2.hours
  CSRF_FAILED = 'csrf_failed'
  COLLAPSIBLE_WINDOW = 5.minutes

  before_destroy :destroy_response_content

  belongs_to :protocol_subscription
  has_one :person, through: :protocol_subscription
  has_one :protocol, through: :protocol_subscription
  belongs_to :filled_out_for, class_name: 'Person', optional: true
  belongs_to :filled_out_by, class_name: 'Person', optional: true
  belongs_to :measurement
  belongs_to :invitation_set, optional: true
  validates :open_from, presence: true
  validates :uuid, presence: true, uniqueness: true
  validates :original, inclusion: { in: [true, false] }

  after_initialize do |response|
    next if response.uuid.present?

    loop do
      response.uuid = SecureRandom.uuid
      break if Response.where(uuid: response.uuid).none?
    end
  end

  scope :recently_opened_and_not_invited, lambda {
    where(
      'open_from <= :time_now AND open_from > :recent_past AND invitation_set_id IS NULL ' \
      'AND completed_at IS NULL',
      time_now: Time.zone.now,
      recent_past: RECENT_PAST.ago.in_time_zone
    )
  }
  scope :completed, -> { where.not(completed_at: nil) }
  scope :not_completed, -> { where(completed_at: nil) }
  scope :invited, lambda {
    where.not(invitation_set_id: nil)
  }

  # De expired check hiervoor staat in de view:
  scope :opened, lambda {
    where('open_from <= :time_now AND completed_at IS NULL', time_now: Time.zone.now)
  }

  def self.opened_and_not_expired
    opened.reject(&:expired?)
  end

  scope :future, lambda {
    where('open_from > :time_now', time_now: Time.zone.now)
  }

  def self.stop_subscription_token(answer_key, answer_value, response_id)
    Digest::SHA256.hexdigest("#{answer_key}|#{answer_value}|#{response_id}|#{ENV.fetch('STOP_SUBSCRIPTION_SALT', nil)}")
  end

  # rubocop:disable Metrics/AbcSize
  def self.in_week(options = {})
    raise('Only :week_number and :year are valid options!') if (options.keys - %i[week_number year]).present?

    # According to
    # https://stackoverflow.com/questions/13075617/rails-3-2-8-how-do-i-get-the-week-number-from-rails,
    # using %U is bad, hence week_number = Time.zone.now.strftime('%U') is off by one.
    # instead, use the Date.cweek function
    week_number = (options[:week_number] || Time.zone.now.to_date.cweek).to_i
    year = (options[:year] || Time.zone.now.to_date.cwyear).to_i

    date = Date.commercial(year, week_number, 1).in_time_zone
    between_dates(date.beginning_of_week.in_time_zone, date.end_of_week.in_time_zone)
  end

  # rubocop:enable Metrics/AbcSize

  def self.between_dates(from_date, to_date)
    where(
      'open_from <= :end_of_week AND open_from > :start_of_week',
      start_of_week: from_date, end_of_week: to_date
    )
  end

  def self.after_date(date)
    where('open_from > :date', date: date)
  end

  def unsubscribe_url
    Rails.application.routes.url_helpers.questionnaire_path(uuid: uuid)
  end

  def last?
    protocol_subscription.responses.last == self
  end

  def future?
    open_from > Time.zone.now
  end

  def still_possible?
    future? || (!expired? && !completed?)
  end

  def future_or_current?
    future? || !expired?
  end

  def completed?
    completed_at.present?
  end

  # Sort by descending priority first, and then ascending open_from.
  # Show items with priority nil after any items with non-nil priority.
  def priority_sorting_metric
    [-1 * (measurement.priority.presence || (Measurement::MIN_PRIORITY - 1)), open_from]
  end

  def open_from_sorting_metric
    [open_from, -1 * (measurement.priority.presence || (Measurement::MIN_PRIORITY - 1))]
  end

  def csrf_failed?
    cached_values = values
    return false if cached_values.blank?

    cached_values[CSRF_FAILED].present?
  end

  def complete!
    first_complete = completed_at.blank?
    update!(completed_at: Time.zone.now,
            filled_out_by: protocol_subscription.person,
            filled_out_for: protocol_subscription.filling_out_for)
    update_distribution(first_complete)

    # Only push the subscription for this response if it was an original response
    return unless first_complete && protocol_subscription.protocol.push_subscriptions.present? &&
                  !csrf_failed? && original?

    PushSubscriptionsJob.perform_later(self)
  end

  def remote_content
    ResponseContent.find(content) if content.present?
  end

  def values
    rcontent = remote_content
    return rcontent&.content if rcontent&.content.nil? || rcontent&.scores.blank?

    rcontent&.content&.merge(rcontent&.scores)
  end

  def expired?
    response_expired? || protocol_subscription.ended?
  end

  def expires_at
    if measurement.open_duration.present?
      TimeTools.increase_by_duration(open_from, measurement.open_duration)
    else
      protocol_subscription.end_date
    end
  end

  def determine_student_mentor
    student = nil
    mentor = nil
    if protocol_subscription.mentor?
      student = protocol_subscription.filling_out_for
      mentor = protocol_subscription.person
    else # we are student
      student = protocol_subscription.person
      mentor = student.role.group == Person::STUDENT ? student.mentor : nil # Student can in theory just be a person
    end

    [student, mentor]
  end

  # Whether the person filled out the questionnaire of this response since the given time, through any response.
  # The completed response can be a different one than this response, for example an older open response of the same
  # measurement (shown first when following an invitation link), a response for another group's protocol
  # subscription, or a one-time response of a different protocol with the same questionnaire. Mentors fill out the
  # same questionnaire for multiple students, so for mentors we only consider responses for the same student.
  def questionnaire_completed_since?(time)
    scope = Response.completed
                    .where(completed_at: time..)
                    .where.not(id: id)
                    .joins(:protocol_subscription, :measurement)
                    .where(protocol_subscriptions: { person_id: protocol_subscription.person_id },
                           measurements: { questionnaire_id: measurement.questionnaire_id })
    if protocol_subscription.person.mentor?
      scope = scope.where(protocol_subscriptions: { filling_out_for_id: protocol_subscription.filling_out_for_id })
    end
    scope.exists?
  end

  def response_expired?
    measurement.open_duration.present? &&
      Time.zone.now > TimeTools.increase_by_duration(open_from, measurement.open_duration)
  end

  # Should return the responses that have the same open_from time and belong to the same measurement and are filled out
  # by the same person. Here we specifically look for instances that are not filled out yet, so we don't overwrite any
  # existing data.
  def collapsible_duplicates
    clones.where(completed_at: nil)
  end

  # Returns external identifiers in an array. Uses the cloned responses to find all external identifiers
  # belonging to cloned responses.
  def external_identifiers
    result = Set.new
    result.add(external_identifier) if external_identifier.present?
    if measurement.collapse_duplicates?
      clones.each do |clone_response|
        result.add(clone_response.external_identifier) if clone_response.external_identifier.present?
      end
    end
    result.to_a
  end

  delegate :external_identifier, to: :protocol_subscription

  # Returns the localized and evaluated invitation text for this response.
  def invitation_text
    GenerateInvitationText.run!(response: self)
  end

  # Returns all the invitation texts for the group and cloned responses.
  def invitation_texts
    result = Set.new
    result.add(invitation_text)
    if measurement.collapse_duplicates?
      clones.each do |clone_response|
        result.add(clone_response.invitation_text)
      end
    end
    result.to_a
  end

  def needs_prefilling?
    measurement.prefilled?
  end

  private

  # Find responses scheduled at the same time of other instances of the same protocol subscription.
  def clones
    protocol_subscription_ids = person.protocol_subscriptions.active.where.not(id: protocol_subscription_id)

    Response.where('open_from <= :the_future AND open_from > :the_past',
                   the_future: TimeTools.increase_by_duration(open_from, COLLAPSIBLE_WINDOW),
                   the_past: TimeTools.increase_by_duration(open_from, -1 * COLLAPSIBLE_WINDOW)).where(
                     measurement_id: measurement_id,
                     protocol_subscription_id: protocol_subscription_ids
                   )
  end

  def update_distribution(first_complete)
    return unless Rails.application.config.settings.feature_toggles.realtime_distributions

    if first_complete
      # Simply add the results of the current response
      UpdateDistributionJob.perform_later(id)
    else
      # We don't know what the old answers were, so recalculate the whole questionnaire
      CalculateDistributionJob.perform_later(id)
    end
  end

  # Removes the {#ResponseContent}s attached to this {#Response}.
  def destroy_response_content
    ResponseContent.where(id: content).delete if content.present?
  end
end
