# frozen_string_literal: true

class SendInvitationsJob < ApplicationJob
  queue_as :default

  def perform(invitation_set)
    invitation_set.reload
    # Since this can be the reminder notification, which is sent hours later,
    # check again for expiration, already completed, still open, active, not
    # ended, and so on.
    open_responses = invitation_set.responses.opened_and_not_expired
    open_responses = open_responses.select do |response|
      response.measurement.should_invite? &&
        response.protocol_subscription.active? &&
        response.person.account_active? &&
        # The person may have filled out this questionnaire through a different response than the invited one.
        !response.questionnaire_completed_since?(invitation_set.created_at)
    end

    # We don't want to invite if there are no responses that are open
    return if open_responses.blank?

    if invitation_set.invitation_text.blank?
      invitation_text = create_invitation_text(open_responses)
      invitation_set.update!(invitation_text: invitation_text)
    end

    finalize_and_schedule_invitation_set(invitation_set)
  end

  def max_attempts
    2
  end

  def reschedule_at(current_time, _attempts)
    current_time + 1.hour
  end

  private

  # Generates an invitation text based on all the responses
  def create_invitation_text(responses)
    result = Set.new
    responses.each do |response|
      # NOTE: If the generate invitation text spits out a random response,
      #       and we have multiple responses for people to fill out, then you will see the same
      #       amount of invitation texts here joined with a &.
      result.add(response.invitation_text)
    end
    result.to_a.join(' & ')
  end

  def finalize_and_schedule_invitation_set(invitation_set)
    invitation_token = invitation_set.invitation_tokens.create!
    plain_text_token = invitation_token.token_plain
    send_invitations(invitation_set, plain_text_token)
  end

  def send_invitations(invitation_set, plain_text_token)
    invitation_set.invitations.each do |invitation|
      invitation.sending!
      SendInvitationJob.perform_later(invitation, plain_text_token)
    end
  end
end
