/****** Object:  Table [dbo].[tblPdfApiParams]    Script Date: 2026. 11. 17. ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[tblPdfApiParams](
	[id] [int] IDENTITY(1,1) NOT NULL,
	[ApiUrl] [varchar](500) NOT NULL,
	[ApiKey] [nvarchar](200) NOT NULL,
	[ApiSecret] [nvarchar](200) NOT NULL,
	[Workspace] [nvarchar](200) NOT NULL,
	[TemplateID] [varchar](100) NOT NULL,
	[TemplateID_EN] [varchar](100) NULL,
	[ActiveFlg] [bit] NOT NULL,
PRIMARY KEY CLUSTERED 
(
	[id] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON, OPTIMIZE_FOR_SEQUENTIAL_KEY = OFF) ON [PRIMARY]
) ON [PRIMARY]
GO

ALTER TABLE [dbo].[tblPdfApiParams] ADD DEFAULT ('https://us1.pdfgeneratorapi.com/api/v4/documents/generate') FOR [ApiUrl]
GO
ALTER TABLE [dbo].[tblPdfApiParams] ADD DEFAULT ((0)) FOR [ActiveFlg]
GO
