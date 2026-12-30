import Foundation

extension MailImport {
    static func demo() throws -> Self {
        var sample = Self()
        try sample.parse("""
        From alex@example.test Tue Sep 15 11:00:00 2026
        From: Alex Chen <alex@example.test>
        To: Sam <sam@example.test>
        Delivered-To: sam@work.example.test
        Message-ID: <renewal@example.test>
        Date: Tue, 15 Sep 2026 11:00:00 +0000
        Subject: Studio lease renewal
        Content-Type: multipart/mixed; boundary="sample"

        --sample
        Content-Type: text/plain; charset=UTF-8

        The revised terms include a break clause in March. Can we discuss on Friday?
        --sample
        Content-Type: application/pdf
        Content-Disposition: attachment; filename="studio-terms.pdf"

        not searchable
        --sample--
        From sam@example.test Wed Sep 16 12:00:00 2026
        From: Sam <sam@example.test>
        To: Alex Chen <alex@example.test>
        Message-ID: <reply@example.test>
        References: <renewal@example.test>
        Date: Wed, 16 Sep 2026 12:00:00 +0000
        Subject: Re: Studio lease renewal

        Friday at noon works for me.
        From sofia@example.test Tue Oct 20 09:00:00 2026
        From: =?UTF-8?Q?Sof=C3=ADa_Ramos?= <sofia@example.test>
        To: Sam <sam@example.test>
        Date: 20 Oct 2026 09:00:00 +0000
        Subject: Your train tickets
        Content-Type: text/html
        Content-Transfer-Encoding: quoted-printable

        <p>Booking <b>XZ492</b> confirmed. Departure from Madrid at 08:30.</p>
        """, mailbox: "Inbox", mbox: true)
        return sample
    }
}
