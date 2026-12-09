using System.Text;

namespace OpenInbox.Windows.Demo;

public sealed partial class DemoMailbox
{
    private static IEnumerable<SampleThread> SampleThreads()
    {
        yield return Thread("winter-market", "Winter market posters are ready", ["studio", "community"],
            unread: true, starred: true, sent: true, messages:
            [
                Message("winter-market-1", "Maya Chen <maya@northbank.example.com>", 7, 16, 24, """
                    Hi Jordan,

                    I’m pulling together the poster for Saturday’s winter market. Do you have the final hours and the address for the south entrance?

                    Thanks,
                    Maya
                    """),
                Message("winter-market-2", FromAddress, 7, 17, 3, """
                    It’s 10 to 3. The south entrance is on Willow Street, beside the bike racks. I’ll bring painter’s tape on Friday.
                    """, to: "Maya Chen <maya@northbank.example.com>"),
                Message("winter-market-3", "Maya Chen <maya@northbank.example.com>", 8, 9, 42, """
                    The final poster is attached. I made a full-size version for the noticeboards and a smaller one the vendors can share.

                    Can you give the event hours one last look before I send it to the printer? I’ll keep the proof open until noon.

                    Thanks,
                    Maya

                    On Dec 7, 2026, Jordan Lee wrote:
                    > It’s 10 to 3. The south entrance is on Willow Street, beside the bike racks.
                    """, attachment: ("winter-market-poster.txt", "Winter Market\r\nSaturday, 10 a.m. to 3 p.m.\r\nSouth entrance on Willow Street, beside the bike racks.\r\n"))
            ]);

        yield return Thread("greenway", "Saturday on the greenway?", ["travel"], unread: true, messages:
            [Message("greenway-1", "Theo Brooks <theo.brooks@example.net>", 8, 8, 16, """
                Want to take the greenway out to the old mill Saturday morning? I’m thinking 9 at the footbridge, then coffee on the way back.

                I can bring an extra light if you need one.
                """)]);

        yield return Thread("typography", "A type option for Field Notes", ["studio"], unread: true, messages:
            [Message("typography-1", "Imani Reed <imani@northbank.example.com>", 7, 15, 52, """
                I tried a rounder typeface on the section headings. The narrower one reads better at caption size, so I’d keep it for the map keys.

                Let’s look at both printed before we decide.
                """)]);

        yield return Thread("repair-cafe", "Repair café volunteer shifts", ["community"], starred: true, sent: true, messages:
            [
                Message("repair-cafe-1", "Sam Rivera <sam@bayview.example.org>", 6, 11, 28, """
                    We have two openings for Saturday afternoon, one at the welcome desk and one in the sewing room. Let me know if either fits your schedule.
                    """, cc: "Nora Patel <nora@bayview.example.org>"),
                Message("repair-cafe-2", FromAddress, 7, 12, 7, """
                    Put me down for the welcome desk. I can arrive by 12:30 to lay out the sign-in sheets.
                    """, to: "Sam Rivera <sam@bayview.example.org>", cc: "Nora Patel <nora@bayview.example.org>")
            ]);

        yield return Thread("garden", "Seed swap table map", ["community"], messages:
            [Message("garden-1", "Nora Patel <nora@bayview.example.org>", 7, 10, 5, """
                I’ve attached the room map for the swap. The seed sorting table will sit by the windows, and the kids’ potting station has moved closer to the sink.

                Someone left a box of empty envelopes last year. Do you remember which closet we put it in?
                """, attachment: ("seed-swap-map.txt", "Windows: seed sorting\r\nNear the sink: kids’ potting station\r\nEntrance: check-in\r\n"))]);

        yield return Thread("map-book", "That book on hand-drawn maps", ["reading-list"], messages:
            [Message("map-book-1", "Elena Park <elena.park@example.com>", 6, 18, 39, """
                The one I mentioned at dinner was The Map as Art. A used copy turned up at the shop by the station, so I put it on hold under your name through Friday.

                No pressure if your reading pile is already full.
                """)]);

        yield return Thread("packing-list", "Cabin packing list", ["travel"], messages:
            [Message("packing-list-1", "Luca Bell <luca.bell@example.net>", 6, 9, 12, """
                The cabin has blankets, pans, and a kettle. The host asked us to bring towels and a flashlight for the path down from the parking lot.

                I’m bringing soup for the first night.
                """)]);

        yield return Thread("paint", "Paint samples for the workroom", ["studio"], inbox: false, messages:
            [Message("paint-1", "Maya Chen <maya@northbank.example.com>", 5, 15, 8, """
                I taped the samples near the north window. The warm white looked yellow in the afternoon, so I’d go with the linen shade by the door.
                """)]);

        yield return Thread("potluck", "January potluck", ["community"], category: null, inbox: false, sent: true, messages:
            [Message("potluck-1", FromAddress, 4, 19, 4, """
                Would Sunday the 10th work for the next potluck? I can host and make chili. Feel free to bring a side or just come as you are.
                """, to: "Sam Rivera <sam@bayview.example.org>, Nora Patel <nora@bayview.example.org>")]);

        yield return Thread("photo-walk", "Three photos from the river walk", category: "CATEGORY_SOCIAL", unread: true, messages:
            [Message("photo-walk-1", "Avery Cole <avery.cole@example.net>", 8, 8, 54, """
                Here are the three shots I liked from Sunday. The one with the streetlight reflected in the puddle ended up being my favorite.

                I’m going back after the next rain if you want to join.
                """, attachment: ("river-walk-notes.txt", "River walk\r\n1. The old mill steps\r\n2. A streetlight reflected in a puddle\r\n3. The footbridge\r\n"))]);

        yield return Thread("film-club", "Your film club pick made the shortlist", category: "CATEGORY_SOCIAL", messages:
            [Message("film-club-1", "Harbor Film Club <hello@harborfilms.example.org>", 6, 16, 25, """
                Your pick for January’s screening made it through the first round. We’ll vote at Thursday’s meeting, and the projector room opens at 6:30.
                """)]);

        yield return Thread("bookshop", "The bookshop’s winter shelf", ["reading-list"],
            category: "CATEGORY_PROMOTIONS", unread: true, messages:
            [Message("bookshop-1", "Stairwell Books <hello@stairwellbooks.example.com>", 8, 7, 10, """
                We stocked the front table with short novels, nature essays, and pocket-size cookbooks. The shelf will stay up through the end of December.

                Preview the winter shelf: https://example.com/
                """, html: """
                <h2>The winter shelf</h2>
                <p>We stocked the front table with <strong>short novels, nature essays, and pocket-size cookbooks.</strong></p>
                <p>The shelf will stay up through the end of December.</p>
                <p><a href="https://example.com/">Preview the winter shelf</a></p>
                """)]);

        yield return Thread("bike-shop", "December bike tune-up appointments", category: "CATEGORY_PROMOTIONS", messages:
            [Message("bike-shop-1", "Pedal Yard <service@pedalyard.example.com>", 5, 12, 28, """
                We have weekday tune-up slots for the next two weeks. Drop off before 10 and we can usually have your bike ready by closing.
                """)]);

        yield return Thread("rail", "Train reservation confirmed", ["travel"], category: "CATEGORY_UPDATES", unread: true, messages:
            [Message("rail-1", "Canal Line Rail <tickets@canalline.example.net>", 7, 18, 33, """
                Your Friday reservation is confirmed. The 4:20 p.m. train leaves from Central Station. Your ticket is attached, and the platform number will appear on the boards before departure.
                """, attachment: ("train-reservation.txt", "Fictional sample ticket\r\nFriday, 4:20 p.m.\r\nCentral Station\r\n"))]);

        yield return Thread("library", "Library holds ready for pickup", ["reading-list"], category: "CATEGORY_UPDATES", messages:
            [Message("library-1", "Bayview Library <holds@bayview.example.org>", 6, 10, 47, """
                Two items are waiting on the holds shelf at the East Branch. We’ll keep them there through December 14. The branch closes at 6 p.m. on weekdays.
                """)]);
    }

    private static SampleThread Thread(string id, string subject, string[]? labels = null,
        string? category = "CATEGORY_PERSONAL", bool unread = false, bool starred = false, bool inbox = true,
        bool sent = false, params MailMessage[] messages)
    {
        var latest = messages[^1];
        var sender = messages.LastOrDefault(message => message.From != FromAddress)?.From ?? latest.From;
        string displaySender = sender.Split('<', 2)[0].Trim();
        var mail = new MailConversation(id, subject, displaySender, Snippet(latest.Text), latest.Date,
            Array.AsReadOnly(labels ?? []), unread, starred, inbox, IsTrashed: false,
            HasAttachments: messages.Any(message => message.Attachments.Count > 0), Messages: Array.AsReadOnly(messages));
        return new SampleThread(mail, category, sent);
    }

    private static MailMessage Message(string id, string from, int day, int hour, int minute, string text,
        string? to = null, string cc = "", string? html = null, (string Name, string Contents)? attachment = null)
    {
        var date = new DateTimeOffset(2026, 12, day, hour, minute, 0, TimeSpan.FromHours(-5));
        MailAttachment[] attachments = [];
        if (attachment is { } item)
        {
            var bytes = Encoding.UTF8.GetBytes(item.Contents);
            attachments = [new MailAttachment(id, "0", item.Name, "text/plain", bytes.Length, bytes)];
        }

        return new MailMessage(id, from, to ?? FromAddress, cc, date, text, html, Array.AsReadOnly(attachments),
            $"<{id}@example.com>");
    }
}
