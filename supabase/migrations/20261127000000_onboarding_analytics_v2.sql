-- Expand onboarding_events check constraints for Phase 4-5 funnel events and planning guide topic.
alter table public.onboarding_events
    drop constraint if exists onboarding_events_event_check,
    add constraint onboarding_events_event_check check (event in (
        'setup_started','setup_completed','setup_skipped','setup_deferred',
        'quick_start_selected','practice_completed','checklist_completed',
        'guide_opened','guide_topic_opened','guide_topic_completed','guide_action','guide_dismissed',
        'return_dismissed','return_resumed','first_expense_saved','invitation_accepted'
    ));

alter table public.onboarding_events
    drop constraint if exists onboarding_events_topic_check,
    add constraint onboarding_events_topic_check check (topic in (
        'trips','expenses','balances','planning',
        'practice','createTrip','openTrip','addExpense','members',
        'sampleTrip','explore','joinLink'
    ));

notify pgrst, 'reload schema';
