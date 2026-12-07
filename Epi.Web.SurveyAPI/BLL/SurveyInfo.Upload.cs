using System.Web;
using Epi.Web.SurveyAPI.Web.Common.Xml;

namespace Epi.Web.SurveyAPI.BLL
{
    public partial class SurveyInfo
    {
        public string GetSurveyXml(HttpPostedFileBase NewFile)
        {
            using (var package = new OfficeOpenXml.ExcelPackage(NewFile.InputStream))
            {
                OfficeOpenXml.ExcelWorkbook workbook = package.Workbook;
                return SurveyXml.BuildXml(workbook).ToString();
            }
        }
    }
}
