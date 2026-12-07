using System.Runtime.Serialization;
using System.Web;

namespace Epi.Web.SurveyAPI.Web.Common.Criteria
{
    public partial class SurveyInfoCriteria
    {
        [DataMember]
        public HttpPostedFileBase FileInputStream { get; set; }
    }
}
