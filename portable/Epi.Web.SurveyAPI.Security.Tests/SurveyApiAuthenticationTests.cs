using Epi.Web.SurveyAPI.Web.Common.Security;
using NUnit.Framework;

namespace Epi.Web.SurveyAPI.Security.Tests
{
    [TestFixture]
    public class SurveyApiAuthenticationTests
    {
        private static readonly string ValidKey = new string('a', 64);

        [Test]
        public void Key_requires_exactly_64_ascii_hexadecimal_characters()
        {
            Assert.That(SurveyApiAuthentication.IsValidKey(ValidKey), Is.True);
            Assert.That(SurveyApiAuthentication.IsValidKey(new string('F', 64)), Is.True);
            Assert.That(SurveyApiAuthentication.IsValidKey(null), Is.False);
            Assert.That(SurveyApiAuthentication.IsValidKey(new string('a', 63)), Is.False);
            Assert.That(SurveyApiAuthentication.IsValidKey(new string('a', 65)), Is.False);
            Assert.That(SurveyApiAuthentication.IsValidKey(new string('a', 63) + "g"), Is.False);
            Assert.That(SurveyApiAuthentication.IsValidKey(new string('a', 63) + "\uff46"), Is.False);
        }

        [Test]
        public void Authorization_requires_https_and_exact_matching_valid_keys()
        {
            Assert.That(SurveyApiAuthentication.IsAuthorized(ValidKey, ValidKey, true), Is.True);
            Assert.That(SurveyApiAuthentication.IsAuthorized(ValidKey, ValidKey, false), Is.False);
            Assert.That(SurveyApiAuthentication.IsAuthorized(ValidKey, new string('A', 64), true), Is.False);
            Assert.That(SurveyApiAuthentication.IsAuthorized(ValidKey, new string('b', 64), true), Is.False);
            Assert.That(SurveyApiAuthentication.IsAuthorized(null, ValidKey, true), Is.False);
            Assert.That(SurveyApiAuthentication.IsAuthorized(ValidKey, null, true), Is.False);
        }
    }
}
