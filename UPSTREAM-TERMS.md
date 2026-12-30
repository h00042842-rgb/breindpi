# Additional terms retained from the upstream NetFix project

The upstream NetFix README states that derivative builds and forks are subject to additional conditions under GPL-3.0 Section 7. This repository preserves those conditions as published by the upstream author. This document is a project compliance notice, not legal advice.

1. **Distinct branding.** A derivative must not use the NetFix name, a confusingly similar name, the original shield logo or the original promotional materials as its own identity. This project uses the name BreinDPI and a separately generated icon.

2. **First-run notice.** On first launch the application displays the required notice that this is an unofficial NetFix fork, that rupleide has no relationship to or responsibility for this build, and that the original clean NetFix is available at https://github.com/rupleide/NetFix.

3. **Persistent fork marking and identity.** The main window title and About panel display the exact marker `(fork of NetFix by rupleide)`. The assembly/application identity is distinct from the original application.

4. **Donations.** The fork must not use the original author's name or NetFix name for its own promotion or fundraising. Existing upstream donation details, where retained in inherited UI, are not replaced with BreinDPI payment details.

5. **No upstream update API for the fork.** The derivative must not use the original NetFix GitHub API to update the derivative. BreinDPI's app updater targets only https://github.com/h00042842-rgb/breindpi. The custom Zapret 2 path also does not query Flowseal to replace the bundled payload.

6. **Corresponding source with binaries.** Every published executable release must include a direct link to the complete corresponding open source. The BreinDPI release workflow attaches `BreinDPI-source.zip` alongside the Windows installer and portable package.

Required first-run warning:

> ВНИМАНИЕ! Вы запускаете неофициальный форк программы NetFix. Оригинальный автор (rupleide) не имеет отношения к этой сборке, не гарантирует её безопасность и не оказывает поддержку. Оригинальный чистый NetFix доступен по адресу: github.com/rupleide/NetFix

Original project: https://github.com/rupleide/NetFix
