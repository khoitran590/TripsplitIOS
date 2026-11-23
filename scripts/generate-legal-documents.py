"""Single source for the Privacy Policy and Terms of Use.

Edit the text here, bump VERSION and UPDATED, then run from the repository root:

    python3 scripts/generate-legal-documents.py

It rewrites Tripsplit/LegalDocuments.swift (in-app) and docs/legal/*.html (hosted).
"""
import html, os, sys

ROOT = sys.argv[1] if len(sys.argv) > 1 else os.getcwd()
VERSION = "2026-11-14"
UPDATED = "November 14, 2026"
EMAIL = "support@tripsplit.app"

PRIVACY = [
("Who we are", [
 "TripSplit is an iOS app for planning trips and splitting shared expenses. It is operated by Peter Tran, an individual developer, who is the controller of the personal information described here. You can reach us at support@tripsplit.app.",
 "This policy explains what TripSplit collects, why, who receives it, and the choices you have. TripSplit has no advertising, does not sell personal information, and contains no third-party tracking or analytics software.",
]),
("Information you give us", [
 "Account: your email address and a password. Passwords are handled by our authentication provider and are never readable by us.",
 "Profile: your display name and, if you add them, a profile photo, birthday, bio, home base, languages, travel styles, places you have visited, a bucket list, and the sections you choose to show to others.",
 "Trips and money records: trip names, destinations, dates, budgets, members, expenses, how each expense is split, settlements, the payment method label you record, comments, and receipt photos you attach. TripSplit records who owes whom. It never moves money and never asks for bank or card details.",
 "Plans and places: itineraries, saved map places, and community trip guides you write, including any cover photo.",
 "Feed: posts, photos, comments, reactions, and any place you tag on a post. A tagged place is stored with its name and map coordinates.",
 "People: friend requests and friendships, accounts you block, and the email addresses of people you invite to a trip.",
 "Reports and support: the reason and details you submit when you report content, and anything you email to support.",
 "Choices: your decisions about cloud AI features and usage measurement.",
]),
("Information collected automatically", [
 "Usage measurement: while it is turned on, TripSplit records a small set of onboarding and guide events (for example that setup started or a guide topic was opened) with a timestamp and elapsed time, linked to your account. These events never contain names, trip details, receipt contents, or amounts.",
 "AI usage counters: when you use a cloud AI feature we record that a request was made, when, and whether it succeeded, so we can enforce fair-use limits. The content of the request is not stored.",
 "Technical data: our hosting provider processes your IP address and basic request information to deliver and secure the service. Server logs record outcomes and timings, not the content of your trips, receipts, or prompts.",
]),
("Location", [
 "If you allow location access, TripSplit uses your device location to center the map and show nearby places. It is used on your device and in map requests handled by Apple Maps. TripSplit does not store your device location on its servers and does not track your location in the background.",
 "Places you deliberately add, such as a destination, an itinerary stop, a saved place, or a tag on a feed post, are saved as part of that content. You can turn location access off at any time in iOS Settings; every feature except centering on your position keeps working.",
]),
("How we use information", [
 "We use your information to provide the features you ask for: creating your account, syncing trips between members, calculating balances, scanning receipts, drafting itineraries, showing maps, delivering invitations, and displaying your profile and posts.",
 "We also use it to keep the service safe (reviewing reports, enforcing blocks and usage limits, preventing abuse), to respond to support requests, and, where usage measurement is on, to understand whether setup and the in-app guide are working.",
 "Where privacy law requires a legal basis, we rely on performing our agreement with you for core features, your consent for cloud AI processing, and our legitimate interest in a safe and improving product for safety work and usage measurement.",
]),
("Who can see your information", [
 "Trip members: everyone in a trip can see and edit that trip's details, expenses, receipts, settlements, itinerary, and feed, and can see your name and profile photo.",
 "Friends and profile links: people you share your profile link with can see the profile sections you have left visible. Your birthday and bucket list stay hidden unless you turn them on.",
 "Community guides: a guide you publish, including its cover photo and your display name, can be read by anyone using TripSplit, including people who are not signed in.",
 "People you invite: an invitation email shows your name and the trip name to the address you entered.",
 "Blocking someone hides your feed content from each other and prevents feed interaction in both directions.",
]),
("Service providers", [
 "Supabase hosts TripSplit's database, sign-in system, and file storage, and sends account emails such as confirmation and password-reset messages.",
 "Anthropic (Claude) and Google (Gemini) process receipt photos and itinerary planning details, only after you give consent for that purpose. See the next section.",
 "Resend delivers trip invitation emails. It receives the invitee's email address, your display name, and the trip name.",
 "Apple provides maps, place search, and directions through Apple Maps. Searches and, if you allow it, your location are sent to Apple under Apple's privacy policy.",
 "ExchangeRate-API (open.er-api.com) supplies currency rates. The app requests rates for a currency code directly from this service, which therefore sees your IP address but no account or trip information.",
 "We do not share personal information with anyone else except when required by law or to protect someone's safety.",
]),
("Cloud AI features and consent", [
 "Cloud AI is optional and off until you allow it, separately for each purpose. You can revoke either permission at any time in Settings, under Privacy & AI.",
 "Receipt scanning: with consent, the receipt photo is sent to Anthropic Claude to read line items, tax, tip, and totals. If Claude cannot complete the scan, the photo is sent to Google Gemini instead. Without consent, scanning runs entirely on your device.",
 "Itinerary planning: with consent, the trip destination, dates, budget, and existing itinerary text are sent to Anthropic Claude, which may search the web for current places. If Claude cannot draft a plan, the same details may be sent to Google Gemini, which may use Google Search. Without consent, you can build the itinerary manually.",
 "TripSplit's servers pass these requests through without saving the photo, prompt, or response. The providers handle the data under their own terms for business API customers, which may include short-term retention for safety and abuse monitoring.",
]),
("Usage measurement", [
 "Usage measurement is on by default. You can turn it off in Settings, under Privacy & AI. Turning it off deletes events that have not yet been sent and stops future collection. Events already sent are deleted when you delete your account.",
]),
("How long we keep information", [
 "Account, profile, trips, posts, and other content are kept until you delete them or delete your account.",
 "Trip invitations expire 72 hours after they are sent.",
 "Usage-measurement events and AI usage counters are kept while your account exists.",
 "Reports you submit are kept as long as needed to review them and to maintain a record of moderation decisions.",
 "Backups and server logs kept by our hosting provider are deleted on that provider's normal schedule.",
]),
("Information stored on your device", [
 "TripSplit keeps your sign-in session in the iOS Keychain and caches trips, images, and your profile on the device so the app works quickly and offline. Trip and image caches use iOS file protection. Signing out or deleting your account removes this cached data, along with map and explore search history.",
 "Private community guide drafts and their draft cover photos stay on this device with iOS file protection. TripSplit sends the guide and any attached cover photo when you choose to publish. Signing out or deleting your account removes the drafts from this device.",
 "Appearance, currency, and similar preferences stay on the device and are not linked to your account.",
]),
("Your choices and rights", [
 "In the app you can edit or remove your profile details and content, choose which profile sections others see, allow or revoke cloud AI, turn off usage measurement, block accounts, export a trip's expenses, sign out, and permanently delete your account.",
 "Depending on where you live, you may have the right to access, correct, delete, or receive a copy of your personal information, to object to or restrict certain processing, and to withdraw consent. Email support@tripsplit.app to make a request; we respond within 30 days and never penalize you for asking.",
 "If you are in the European Economic Area or the United Kingdom, you may also complain to your local data protection authority. If you are a California resident: we do not sell or share personal information as those terms are defined in California law.",
]),
("Deleting your account", [
 "You can delete your account in Settings. Deletion is permanent and removes your profile, uploaded photos, posts, comments, reactions, friendships, invitations, privacy choices, usage events, and the trips you organize.",
 "In trips organized by someone else, expenses and settlements you were part of remain so other members' balances stay correct. Your name is replaced with Deleted User and your profile photo is removed from those records.",
]),
("International transfers", [
 "TripSplit is operated from the United States, and our providers may process information in the United States and other countries. Where required, transfers rely on the safeguards those providers offer, such as standard contractual clauses.",
]),
("Children", [
 "TripSplit is not intended for anyone under 16, and we do not knowingly collect personal information from anyone under 16. If you believe a child has created an account, contact us and we will delete it.",
]),
("Security", [
 "TripSplit uses encrypted connections, private file storage, per-trip access rules enforced by the database, Keychain session storage, and keeps provider credentials on the server rather than in the app. No system is perfectly secure, so please use a strong, unique password.",
]),
("Changes to this policy", [
 "When this policy changes we update the date at the top. If a change materially affects how your information is used, we will also tell you in the app.",
]),
("Contact", [
 "Questions or requests about privacy can be sent to support@tripsplit.app.",
]),
]

TERMS = [
("Agreement", [
 "These Terms of Use are an agreement between you and Peter Tran, the developer of TripSplit. By creating an account or using TripSplit you agree to these terms and to the Community Standards, and you acknowledge the Privacy Policy. If you do not agree, do not use TripSplit.",
]),
("Who can use TripSplit", [
 "You must be at least 16 years old. You are responsible for your account, for keeping your password private, and for activity that happens under your account. Give accurate information and keep one account per person.",
]),
("What TripSplit does and does not do", [
 "TripSplit helps a group record shared trip expenses, see who owes whom, plan itineraries, and share trip updates. It is a record-keeping tool.",
 "TripSplit is not a bank, payment service, or money transmitter. It never moves money, holds funds, or connects to a payment account. Marking a settlement as paid only records what the group tells it. Any payment happens between you and the other person, outside the app, and any dispute about money is between the people involved.",
 "Balances and splits are calculated from what members enter. Check them before you rely on them. Exchange rates come from a third party, are approximate, and may differ from the rate your bank or card applies.",
]),
("AI and travel information", [
 "Receipt scanning and itinerary planning use automated systems that can misread or invent details. Review scanned items and totals before saving them, and confirm opening hours, prices, safety, entry requirements, and availability with the venue or an official source before you travel.",
 "Maps, place details, and suggestions are provided for convenience and are not professional travel, financial, legal, or safety advice.",
]),
("Shared trips", [
 "Everyone in a trip can see and edit its contents. Only invite people you trust with that information, and only send invitations to people who would expect to hear from you. Do not add or expose another person's private information without their permission.",
]),
("Your content", [
 "You keep ownership of what you add to TripSplit, including photos, posts, comments, itineraries, and guides. You give us a worldwide, non-exclusive, royalty-free license to host, store, reproduce, and display that content solely to operate TripSplit and show it to the people you share it with. The license ends when the content is deleted, except for records other trip members rely on as described in the Privacy Policy.",
 "You confirm that you have the right to share what you post and that it does not break the law or anyone else's rights.",
]),
("Community Standards", [
 "TripSplit does not tolerate objectionable content or abusive users. Do not post or send harassment, hate speech, threats, sexual exploitation, sexually explicit or graphically violent material, scams, spam, impersonation, illegal content, or another person's private information.",
 "Do not misuse the service: no attempts to access other people's data, disrupt or overload TripSplit, bypass usage limits, scrape it, or use it to send unsolicited invitations.",
 "You can report any post, comment, guide, or profile and block any account from within the app. Reports are private. We review safety reports within 24 hours and may remove content, restrict features, or suspend or terminate accounts that break these standards, with or without notice.",
]),
("Third-party services", [
 "TripSplit relies on services from Apple, Supabase, Anthropic, Google, Resend, and an exchange-rate provider. Their availability and accuracy are outside our control, and features that depend on them may change or stop working.",
]),
("Changes and availability", [
 "We may add, change, or remove features, and we may suspend the service for maintenance or safety reasons. We may update these terms; if a change is material we will tell you in the app, and continuing to use TripSplit after it takes effect means you accept the updated terms.",
]),
("Ending your use", [
 "You can stop using TripSplit and delete your account at any time in Settings. We may suspend or end your access if you break these terms or if we must do so to protect other people or comply with the law.",
]),
("Disclaimers", [
 "TripSplit is provided as is and as available, without warranties of any kind, whether express or implied, including warranties of merchantability, fitness for a particular purpose, accuracy, and non-infringement, to the fullest extent the law allows. We do not promise that TripSplit will be uninterrupted, error-free, or that data will never be lost. Keep your own record of anything important.",
]),
("Limitation of liability", [
 "To the fullest extent the law allows, Peter Tran is not liable for indirect, incidental, special, consequential, or punitive damages, or for lost money, lost data, or disputes between users, arising from your use of TripSplit. Total liability for any claim is limited to the greater of the amount you paid for TripSplit in the 12 months before the claim or 50 US dollars. Some places do not allow these limits, so parts of this section may not apply to you.",
]),
("Apple", [
 "These terms are between you and Peter Tran, not Apple. Apple is not responsible for TripSplit or its content, has no obligation to provide maintenance or support for it, and is not responsible for addressing claims relating to it, including product liability, legal compliance, consumer protection, or intellectual property claims. Your license to use TripSplit is limited to Apple devices you own or control, as allowed by the App Store usage rules. Apple and its subsidiaries are third-party beneficiaries of these terms and may enforce them. You confirm that you are not in a country subject to a United States government embargo and are not on any United States government list of prohibited or restricted parties.",
]),
("Governing law", [
 "These terms are governed by the laws of the State of California, USA, without regard to its conflict-of-law rules. Courts located in California have jurisdiction over disputes, except where the consumer protection law of the place you live gives you the right to bring a claim there.",
]),
("Contact", [
 "Questions about these terms can be sent to support@tripsplit.app.",
]),
]

DOCS = [("privacyPolicy", "privacy", "TripSplit Privacy Policy", "Privacy Policy", "TripSplit%20Privacy", "Email privacy support", PRIVACY),
        ("termsOfUse", "terms", "TripSplit Terms of Use", "Terms of Use", "TripSplit%20Terms", "Email support", TERMS)]

def sw(s):
    assert "\\" not in s and "%" not in s and "*" not in s and "_" not in s, s
    return '"' + s.replace('"', '\\"') + '"'

out = ['''import SwiftUI

// GENERATED by `scripts/generate-legal-documents.py` — edit the text there, not here.
// The same run writes `docs/legal/privacy.html` and `docs/legal/terms.html`, the hosted
// copies App Store Connect links to, so the two never drift.

/// A legal document shown in-app. Text is `LocalizedStringKey` so it follows the in-app
/// language switch once translations exist (hard rule 8).
struct LegalDocument {
    struct Section: Identifiable {
        let title: LocalizedStringKey
        let paragraphs: [LocalizedStringKey]
        let id: Int
    }

    let title: LocalizedStringKey
    let navigationTitle: LocalizedStringKey
    /// ISO date of the last substantive change. Bump whenever the text changes.
    let version: String
    let lastUpdated: LocalizedStringKey
    let contactLabel: LocalizedStringKey
    let contactURL: URL
    let sections: [Section]
}
''']
for var, slug, title, nav, subject, contact, sections in DOCS:
    out.append(f'''
extension LegalDocument {{
    static let {var} = LegalDocument(
        title: {sw(title)},
        navigationTitle: {sw(nav)},
        version: "{VERSION}",
        lastUpdated: "Last updated {UPDATED}",
        contactLabel: {sw(contact)},
        contactURL: URL(string: "mailto:{EMAIL}?subject={subject}")!,
        sections: [''')
    for i, (head, paras) in enumerate(sections):
        out.append(f"            Section(title: {sw(head)}, paragraphs: [")
        for p in paras:
            out.append(f"                {sw(p)},")
        out.append(f"            ], id: {i}),")
    out.append("        ]\n    )\n}")
out.append('''
/// A legal document as a page; Settings pushes it directly.
struct LegalDocumentPage: View {
    let document: LegalDocument

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(document.title)
                    .font(.app(.title2, .bold))
                    .accessibilityAddTraits(.isHeader)
                Text(document.lastUpdated)
                    .font(.app(.caption))
                    .foregroundStyle(.secondary)
                ForEach(document.sections) { section in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(section.title)
                            .font(.app(.headline))
                            .accessibilityAddTraits(.isHeader)
                        ForEach(Array(section.paragraphs.enumerated()), id: \\.offset) { _, paragraph in
                            Text(paragraph)
                                .font(.app(.body))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Link(destination: document.contactURL) { Text(document.contactLabel) }
                    .font(.app(.body, .semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .navigationTitle(document.navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// A legal document as a sheet, for flows outside Settings (sign-in, AI consent).
struct LegalDocumentSheet: View {
    let document: LegalDocument
    @Environment(\\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LegalDocumentPage(document: document)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
    }
}

/// The privacy policy as a sheet.
struct PrivacyPolicyView: View {
    var body: some View { LegalDocumentSheet(document: .privacyPolicy) }
}
''')
open(os.path.join(ROOT, "Tripsplit/LegalDocuments.swift"), "w").write("\n".join(out))

CSS = "body{font:17px/1.55 -apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;max-width:42rem;margin:0 auto;padding:2rem 1.25rem 4rem;color:#1c1c1e;background:#fff}h1{font-size:1.7rem;margin-bottom:.2rem}h2{font-size:1.15rem;margin-top:2rem}.meta{color:#636366;font-size:.9rem}nav{font-size:.9rem;margin-bottom:2rem}a{color:#0a58ca}@media(prefers-color-scheme:dark){body{background:#000;color:#f2f2f7}.meta{color:#aeaeb2}a{color:#6ea8fe}}"
os.makedirs(os.path.join(ROOT, "docs/legal"), exist_ok=True)
for var, slug, title, nav, subject, contact, sections in DOCS:
    other = "terms" if slug == "privacy" else "privacy"
    other_name = "Terms of Use" if slug == "privacy" else "Privacy Policy"
    h = [f'<!DOCTYPE html>\n<html lang="en">\n<head>\n<meta charset="utf-8">\n<meta name="viewport" content="width=device-width, initial-scale=1">\n<title>{title}</title>\n<style>{CSS}</style>\n</head>\n<body>',
         f'<!-- Generated by scripts/generate-legal-documents.py (version {VERSION}). Do not edit by hand. -->',
         f'<nav><a href="{other}.html">{other_name}</a></nav>',
         f'<h1>{title}</h1>\n<p class="meta">Last updated {UPDATED}</p>']
    for head, paras in sections:
        h.append(f"<h2>{html.escape(head)}</h2>")
        for p in paras:
            e = html.escape(p).replace(EMAIL, f'<a href="mailto:{EMAIL}">{EMAIL}</a>')
            h.append(f"<p>{e}</p>")
    h.append("</body>\n</html>\n")
    open(os.path.join(ROOT, f"docs/legal/{slug}.html"), "w").write("\n".join(h))
print("ok")
