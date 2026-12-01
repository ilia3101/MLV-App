/*!
 * \file SingleFrameExportDialog.cpp
 * \author masc4ii, bouncyball
 * \copyright 2018
 * \brief A class for exporting single frames
 */

#include "SingleFrameExportDialog.h"
#include "ui_SingleFrameExportDialog.h"
#include "StretchFactors.h"

#include <QFileDialog>
#include <QMessageBox>
#include <QSettings>
#include <QDebug>
#include <QStandardPaths>
#include "avir/avirthreadpool.h"

#define APPNAME "MLV App"

//Constructor
SingleFrameExportDialog::SingleFrameExportDialog(QWidget *parent,
                                                 mlvObject_t *pMlvObject,
                                                 QString fileName,
                                                 int frameNr,
                                                 double stretchX,
                                                 double stretchY) :
    QDialog(parent),
    ui(new Ui::SingleFrameExportDialog)
{
    ui->setupUi(this);
    setWindowFlags( Qt::Dialog | Qt::WindowTitleHint | Qt::WindowCloseButtonHint );

    m_pMlvObject = pMlvObject;
    m_fileName = fileName;
    m_frameNr = frameNr;
    m_stretchX = stretchX;
    m_stretchY = stretchY;

    QSettings set( QSettings::UserScope, "magiclantern.MLVApp", "MLVApp" );
    ui->comboBoxCodec->setCurrentIndex( set.value( "singleFrameExportCodec", 0 ).toUInt() );
    m_lastPath = set.value( "lastSingleFramePath", QDir::homePath() ).toString();
}

//Destructor
SingleFrameExportDialog::~SingleFrameExportDialog()
{
    QSettings set( QSettings::UserScope, "magiclantern.MLVApp", "MLVApp" );
    set.setValue( "singleFrameExportCodec", ui->comboBoxCodec->currentIndex() );
    set.setValue( "lastSingleFramePath", m_lastPath );
    delete ui;
}

//Cancel dialog
void SingleFrameExportDialog::on_pushButtonCancel_clicked()
{
    this->reject();
}

//Ok and Export
void SingleFrameExportDialog::on_pushButtonOk_clicked()
{
    if( ui->comboBoxCodec->currentIndex() > 1 ) exportViaQt();
    else if( ui->comboBoxCodec->currentIndex() <= 1 ) exportDng();
    this->accept();
}

//Qt export channel
void SingleFrameExportDialog::exportViaQt()
{
    double stretchX = m_stretchX;
    double stretchY = m_stretchY;
    if( m_stretchY == STRETCH_V_033 ) //Upscale only
    {
        stretchY = 1.0;
        stretchX *= 3.0;
    }

    //File name proposal
    QString saveFileName = m_fileName;
    saveFileName = saveFileName.left( saveFileName.lastIndexOf( "." ) );
    if( ui->comboBoxCodec->currentIndex() == 2 )
        saveFileName.append( QString( "_frame_%1.png" ).arg( m_frameNr + 1 ) );
    else
        saveFileName.append( QString( "_frame_%1.jpg" ).arg( m_frameNr + 1 ) );

    //But take the folder from last export
    saveFileName = QString( "%1/%2" ).arg( m_lastPath ).arg( QFileInfo( saveFileName ).fileName() );

    //File Dialog
    QString fileName;
    if( ui->comboBoxCodec->currentIndex() == 2 )
        fileName = QFileDialog::getSaveFileName( this, tr("Export..."),
                                                 saveFileName,
                                                 "8bit PNG (*.png)" );
    else
        fileName = QFileDialog::getSaveFileName( this, tr("Export..."),
                                                 saveFileName,
                                                 "8bit JPG (*.jpg)" );

    //Exit if not an PNG file or aborted
    if( fileName == QString( "" )
            || !( fileName.endsWith( ".png", Qt::CaseInsensitive )
               || fileName.endsWith( ".jpg", Qt::CaseInsensitive ) ) ) return;

    //Save last path for next time
    m_lastPath = QFileInfo( fileName ).absolutePath();

    //Get frame from library
    uint8_t *pRawImage = (uint8_t*)malloc( 3 * getMlvWidth(m_pMlvObject) * getMlvHeight(m_pMlvObject) * sizeof( uint8_t ) );
    getMlvProcessedFrame8( m_pMlvObject, m_frameNr, pRawImage, 1 );

    uint8_t * imgBufferScaled8;
    imgBufferScaled8 = ( uint8_t* )malloc( getMlvWidth(m_pMlvObject) * stretchX * getMlvHeight(m_pMlvObject) * stretchY * 3 * sizeof( uint8_t ) );

    avir_scale_thread_pool scaling_pool;
    avir::CImageResizerVars vars; vars.ThreadPool = &scaling_pool;
    avir::CImageResizerParamsUltra roptions;
    avir::CImageResizer<> image_resizer( 8, 0, roptions );
    image_resizer.resizeImage( pRawImage,
                                getMlvWidth(m_pMlvObject),
                                getMlvHeight(m_pMlvObject), 0,
                                imgBufferScaled8,
                                getMlvWidth(m_pMlvObject) * stretchX,
                                getMlvHeight(m_pMlvObject) * stretchY,
                                3, 0, &vars );

    if( ui->comboBoxCodec->currentIndex() == 2 )
        QImage( ( unsigned char *) imgBufferScaled8, getMlvWidth(m_pMlvObject) * stretchX, getMlvHeight(m_pMlvObject) * stretchY, QImage::Format_RGB888 )
                .save( fileName, "png", -1 );
    else
        QImage( ( unsigned char *) imgBufferScaled8, getMlvWidth(m_pMlvObject) * stretchX, getMlvHeight(m_pMlvObject) * stretchY, QImage::Format_RGB888 )
                .save( fileName, "jpg", -1 );

    free( imgBufferScaled8 );
    free( pRawImage );
}

//DNG export channel
void SingleFrameExportDialog::exportDng()
{
    //File name proposal
    QString saveFileName = m_fileName;
    saveFileName = saveFileName.left( saveFileName.lastIndexOf( "." ) );
    saveFileName.append( QString( "_frame_%1.dng" ).arg( m_frameNr + 1 ) );
    //But take the folder from last export
    saveFileName = QString( "%1/%2" ).arg( m_lastPath ).arg( QFileInfo( saveFileName ).fileName() );

    //File Dialog
    QString fileName = QFileDialog::getSaveFileName( this, tr("Export..."), saveFileName, "Raw frame as CinemaDNG (*.dng)" );

    //Exit if not an DNG file or aborted
    if( fileName == QString( "" ) || !fileName.endsWith( ".dng", Qt::CaseInsensitive ) ) return;

    //Save last path for next time
    m_lastPath = QFileInfo( fileName ).absolutePath();

    //Init DNG data struct
    dngObject_t * cinemaDng = initDngObject( m_pMlvObject, ui->comboBoxCodec->currentIndex(), 1, m_stretchX, m_stretchY ); // 2nd param: 0 = uncompresed, 1 = lossless

    if( !cinemaDng )
    {
        QMessageBox::critical( this, tr( "%1 – Export Failed" ).arg( APPNAME ), tr( "DNG object initialization failed." ) );
        return;
    }

    QString properties_fn = QDir( QStandardPaths::writableLocation( QStandardPaths::DocumentsLocation ) ).filePath( "mlv-dng-params.txt" );

    // Process and save cDNG frame
#ifdef Q_OS_UNIX
    int error = saveDngFrame( m_pMlvObject, cinemaDng, m_frameNr, fileName.toUtf8().data(), properties_fn.toUtf8().data() );
#else
    int error = saveDngFrame( m_pMlvObject, cinemaDng, m_frameNr, fileName.toLatin1().data(), properties_fn.toLatin1().data() );
#endif

    char errDetailBuf[512] = {0};
    mlv_get_last_error_copy( errDetailBuf, sizeof(errDetailBuf) );

    if( error || errDetailBuf[0] != '\0' )
    {
        QString errDetail = QString::fromUtf8( errDetailBuf );
        QString errText = errDetail.isEmpty()
            ? tr( "Could not export: %1" ).arg( fileName )
            : tr( "Could not export: %1\n\n%2" ).arg( fileName ).arg( errDetail );

        QMessageBox::critical( this, tr( "%1 – Export file error" ).arg( APPNAME ), errText );
    }

    freeDngObject( cinemaDng );
}
